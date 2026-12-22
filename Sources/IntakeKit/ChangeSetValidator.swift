import Foundation

public enum ValidationError: Equatable, Sendable {
    case unknownBead(String), undefinedTempId(String), duplicateTempId(String)
    case selfEdge(String), cycle, missingDelivery(String), preconditionMismatch(String)
    /// An op's `estimateMinutes` is outside `ChangeSetValidator.estimateRange`. `op` is the op's index.
    case estimateOutOfRange(op: Int, minutes: Int)
    /// A `blocks` edge from a need to a task: backwards, since the task depends on the need.
    /// Refs are wire values (`new:n1`, `fd-9`).
    case needEdgeBackwards(need: String, task: String)
    /// A need made to depend on another need; a need depends on nothing.
    case needDependsOnNeed(need: String, on: String)
    /// An `inferred` or `blocked` need with no evidence. `tempId` is the need's.
    case needWithoutEvidence(String)
    /// A field the task tracker (`br`) refuses: a title over 500 characters, a priority outside
    /// 0 to 4, a type over 50 characters, a negative estimate (`BeadFieldRules`). `reason` is in
    /// the human's words. Labels never land here: the validator normalizes them instead.
    case beadFieldRefused(op: Int, field: String, reason: String)
}
public struct ValidationErrors: Error, Equatable, Sendable { public let errors: [ValidationError] }

extension ValidationError {
    /// One sentence an agent can act on — fed back verbatim by `Triage.correctionPrompt`, in the
    /// schema's own words (createTask, tempId, addEdge). Never shown to the human: that is
    /// `userMessage`.
    public var message: String {
        switch self {
        case .unknownBead(let id): "`\(id)` is not in the graph"
        case .undefinedTempId(let t): "`new:\(t)` is referenced, but no createTask or followUp op defines tempId `\(t)`"
        case .duplicateTempId(let t): "tempId `\(t)` is defined by more than one op"
        case .selfEdge(let ref): "an addEdge points `\(ref)` at itself"
        case .cycle: "the blocking edges, together with the graph's existing edges, form a cycle"
        case .missingDelivery(let id): "`\(id)` is in_progress, so its editTask needs a `delivery` rating"
        case .preconditionMismatch(let id): "the `pre` for `\(id)` does not match its current status and assignee in the graph"
        case .estimateOutOfRange(let op, let minutes):
            "op \(op) has estimateMinutes \(minutes), which is outside \(ChangeSetValidator.estimateRange.lowerBound) to \(ChangeSetValidator.estimateRange.upperBound); give whole minutes in that range, or null"
        case .needEdgeBackwards(let need, let task):
            "an addEdge of kind blocks goes from the need `\(need)` to `\(task)`, which is backwards: the task depends on the need, so write `from: \"\(task)\"`, `to: \"\(need)\"`"
        case .needDependsOnNeed(let need, let on):
            "an addEdge of kind blocks makes the need `\(need)` depend on the need `\(on)`; a need depends on nothing, so remove it or merge the two needs"
        case .needWithoutEvidence(let t):
            "the need tempId `\(t)` has source inferred or blocked but no `evidence`; quote the exact task text that implies it"
        case .beadFieldRefused(let op, let field, let reason):
            "op \(op)'s `\(field)` would be refused by the task tracker: \(reason)"
        }
    }
    /// The same failure for the human, when the corrected change set fails too (spec §11): in
    /// tasks, never beads, and without the schema's op names (spec §2). Fed to the human as
    /// `message` once, it read "no createTask or followUp op defines tempId `t1`".
    public var userMessage: String {
        switch self {
        case .unknownBead(let id): "\(id) is not a task in the graph"
        case .undefinedTempId: "a dependency names a new task the plan never creates"
        case .duplicateTempId: "two new tasks were given the same name"
        case .selfEdge: "a task was made to depend on itself"
        case .cycle: "the new dependencies, with the graph's own, go round in a circle"
        case .missingDelivery(let id): "\(id) is in progress, so its edit needs a rating for how to tell its holder"
        case .preconditionMismatch(let id): "\(id)'s status or holder doesn't match the task graph"
        case .estimateOutOfRange(_, let minutes): "a task's time estimate of \(minutes) minutes is out of range"
        case .needEdgeBackwards: "a need was made to wait on the task that needs it"
        case .needDependsOnNeed: "a need was made to wait on another need"
        case .needWithoutEvidence: "a need the planner found has no quote saying why it is needed"
        case .beadFieldRefused(_, _, let reason): reason
        }
    }
}

public struct ValidatedChangeSet: Equatable, Sendable {
    public let changeSet: ChangeSet
    /// Indices of `addEdge` ops whose dependent is an EXISTING bead and dependency a NEW one.
    /// Computed here, never taken from the agent: such an edge blocks a live bead the moment
    /// it is written (observed on br 0.6.0), so it waits for release.
    public let heldOpIndices: Set<Int>
    /// What validation changed without failing, in the human's words (visual refs dropped).
    public var warnings: [String] = []
}

public enum ChangeSetValidator {
    /// Whole minutes one agent needs from claim to close: a minute to four hours. A task the planner
    /// expects past about two hours is split instead (`Triage.changeSetRulesText`), so 240 leaves
    /// room without letting a person's day-sized number through.
    public static let estimateRange = 1...240

    /// `knownVisuals`: the ids of the visuals the plan has. nil skips the visual check, which is
    /// right for every caller that predates visuals. `Set()` is different: it means the plan
    /// has no visuals, so every `visualRefs` entry is dropped. `visualStates` names each known
    /// visual's states; a ref's state outside them is dropped. `knownArchKeys` is the same for
    /// `archRefs` (`PlanArchKeys.keys(in:)`). Drops are `warnings`, not errors.
    ///
    /// `accepted`: a change set an earlier round already passed, which `cs` builds on (a patch
    /// round's base, the review's plan). An op it holds unchanged keeps its estimate even outside
    /// `estimateRange`: the range arrived on 2026-11-27, after plans had estimates up to 900
    /// minutes, and holding a patch to ops it never touched sent a Polish 5 correction to rewrite
    /// 56 whole tasks, past Gemini's 64K-token reply. Every op a round writes is still checked.
    public static func validate(_ cs: ChangeSet, against graph: GraphSnapshot,
                                knownVisuals: Set<String>? = nil,
                                visualStates: [String: Set<String>] = [:],
                                knownArchKeys: Set<String>? = nil,
                                accepted: ChangeSet? = nil) -> Result<ValidatedChangeSet, ValidationErrors> {
        var errors: [ValidationError] = []
        var temps = Set<String>()
        for op in cs.ops {
            let t: String? = switch op { case .createBead(let b): b.tempId; case .followUp(let t, _, _, _, _, _): t; default: nil }
            if let t { if !temps.insert(t).inserted { errors.append(.duplicateTempId(t)) } }
        }
        func check(_ ref: BeadRef) {
            switch ref {
            case .existing(let id): if graph.beads[id] == nil { errors.append(.unknownBead(id)) }
            case .new(let t): if !temps.contains(t) { errors.append(.undefinedTempId(t)) }
            }
        }
        // Needs: the new ones by tempId and the graph's (labeled `need`). An op an earlier round
        // accepted unchanged is not held to the need rules, as with estimates: a plan saved before
        // they existed must not be stuck correcting edges no round wrote.
        let newNeeds = Set(cs.ops.compactMap { op -> String? in
            if case .createBead(let b) = op, b.need != nil { b.tempId } else { nil }
        })
        func isNeed(_ ref: BeadRef) -> Bool {
            switch ref {
            case .new(let t): newNeeds.contains(t)
            case .existing(let id): graph.beads[id]?.labels.contains("need") ?? false
            }
        }
        func written(_ i: Int) -> Bool { !(accepted?.ops.contains(cs.ops[i]) ?? false) }
        var held = Set<Int>()
        var ops = cs.ops
        var warnings: [String] = []
        var blocking: [(String, String)] = graph.edges.map { ($0.dependent, $0.dependency) }
        func checkEstimate(_ minutes: Int?, op i: Int) {
            guard let minutes, !estimateRange.contains(minutes) else { return }
            if let accepted, accepted.ops.contains(cs.ops[i]) { return }
            errors.append(.estimateOutOfRange(op: i, minutes: minutes))
        }
        // br's own field rules, for the ops a round wrote. An op an earlier round accepted is left
        // to the release gate (`BeadFieldRules.problems`), which blocks release with the reason
        // instead of failing the whole review's read.
        for problem in BeadFieldRules.problems(in: cs) where problem.field != "labels" && written(problem.op) {
            errors.append(.beadFieldRefused(op: problem.op, field: problem.field, reason: problem.reason))
        }
        // Labels br refuses are rewritten, never failed: a label is a tag, `mlt/editor` means what
        // `mlt-editor` means, and a correction round costs a model turn to change one character.
        // Every op, accepted or not, since a plan written before this rule must still release.
        var relabeled: [String: (to: String?, count: Int)] = [:]
        var relabelOrder: [String] = []
        for (i, op) in cs.ops.enumerated() {
            switch op {
            case .createBead(var bead):
                let normalized = BeadFieldRules.normalizedLabels(bead.labels)
                if normalized != bead.labels {
                    for label in bead.labels where BeadFieldRules.labelProblem(label) != nil {
                        if relabeled[label] == nil { relabelOrder.append(label) }
                        relabeled[label] = (BeadFieldRules.normalizedLabel(label), (relabeled[label]?.count ?? 0) + 1)
                    }
                    bead.labels = normalized
                    ops[i] = .createBead(bead)
                }
                checkEstimate(bead.estimateMinutes, op: i)
                if let need = bead.need, need.source != .declared, written(i),
                   need.evidence?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    errors.append(.needWithoutEvidence(bead.tempId))
                }
                // A ref to a visual the plan no longer has, or to a state its visual lacks, is
                // dropped with a warning, never a failure (V4 final review, A-I2, A-M5): a block
                // removed after encode must not block release or pause polish.
                if let known = knownVisuals, let refs = bead.visualRefs {
                    var kept: [VisualRef] = []
                    for var ref in refs {
                        guard known.contains(ref.visualID) else {
                            warnings.append("Task \u{201C}\(bead.title)\u{201D} no longer cites \(ref.visualID): the visual was removed")
                            continue
                        }
                        if let states = visualStates[ref.visualID] {
                            for state in ref.states where !states.contains(state) {
                                warnings.append("Task \u{201C}\(bead.title)\u{201D} cites state \(state) of \(ref.visualID), which the visual does not have; it was dropped")
                            }
                            ref.states = ref.states.filter(states.contains)
                        }
                        kept.append(ref)
                    }
                    if kept != refs { bead.visualRefs = kept; ops[i] = .createBead(bead) }
                }
                // The same for architecture refs: a key the plan's `fd-arch` block(s) no longer
                // have is dropped with a warning. A plan with no block (`Set()`) drops every ref.
                if let known = knownArchKeys, let refs = bead.archRefs {
                    // Known keys only, each once, in the order the agent wrote them.
                    var seen = Set<String>()
                    let kept = refs.filter { known.contains($0) && seen.insert($0).inserted }
                    for ref in refs where !known.contains(ref) {
                        warnings.append("Task \u{201C}\(bead.title)\u{201D} no longer cites \(ref): the plan's architecture block has no such entry")
                    }
                    if kept != refs { bead.archRefs = kept; ops[i] = .createBead(bead) }
                }
            case .addEdge(let from, let to, let kind):
                check(from); check(to)
                if from == to { errors.append(.selfEdge(from.wireValue)) }
                if case .existing = from, case .new = to { held.insert(i) }
                if kind != .related { blocking.append((from.wireValue, to.wireValue)) }
                if kind == .blocks, isNeed(from), written(i) {
                    errors.append(isNeed(to) ? .needDependsOnNeed(need: from.wireValue, on: to.wireValue)
                                             : .needEdgeBackwards(need: from.wireValue, task: to.wireValue))
                }
            case .editBead(let id, let set, let pre, let delivery):
                check(.existing(id))
                checkEstimate(set.estimateMinutes, op: i)
                if let bead = graph.beads[id] {
                    if pre != bead.precondition { errors.append(.preconditionMismatch(id)) }
                    if bead.status == "in_progress", delivery == nil { errors.append(.missingDelivery(id)) }
                }
            case .reopen(let id, _, let pre):
                check(.existing(id))
                if let bead = graph.beads[id], pre != bead.precondition { errors.append(.preconditionMismatch(id)) }
            case .followUp(_, let of, _, _, let pre, let minutes):
                check(.existing(of))
                checkEstimate(minutes, op: i)
                if let bead = graph.beads[of], pre != bead.precondition { errors.append(.preconditionMismatch(of)) }
            }
        }
        if hasCycle(blocking) { errors.append(.cycle) }
        for label in relabelOrder {
            guard let (to, count) = relabeled[label] else { continue }
            let tasks = count == 1 ? "1 task" : "\(count) tasks"
            let rule = "the task tracker allows only letters, digits, -, _ and : in a label, up to \(BeadFieldRules.maxLabelLength) characters"
            warnings.append(to.map { "The label \u{201C}\(label)\u{201D} on \(tasks) becomes \u{201C}\($0)\u{201D}: \(rule)" }
                            ?? "The label \u{201C}\(label)\u{201D} on \(tasks) is dropped: \(rule)")
        }
        var checked = cs
        checked.ops = ops
        return errors.isEmpty ? .success(ValidatedChangeSet(changeSet: checked, heldOpIndices: held, warnings: warnings))
                              : .failure(ValidationErrors(errors: errors))
    }

    static func hasCycle(_ edges: [(String, String)]) -> Bool {
        var adj: [String: [String]] = [:]
        for (a, b) in edges { adj[a, default: []].append(b) }
        var state: [String: Int] = [:]           // 1 = on stack, 2 = done
        func visit(_ n: String) -> Bool {
            if state[n] == 1 { return true }
            if state[n] == 2 { return false }
            state[n] = 1
            for m in adj[n, default: []] where visit(m) { return true }
            state[n] = 2
            return false
        }
        return adj.keys.contains { visit($0) }
    }
}
