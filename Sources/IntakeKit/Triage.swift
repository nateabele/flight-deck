import Foundation

public enum TriageResult: Equatable, Sendable {
    case questions([StructuredQuestion])
    case recommendation(preset: Preset, reason: String, changeSet: ChangeSet?)
}

/// The triage prompt, its strict JSON output schema, and the decoder for that schema
/// (pipeline step 2, spec §4). Triage reads the live task graph read-only and returns
/// either clarifying questions or a fidelity recommendation — at Single-task fidelity, with the
/// full change set already encoded, since Single task has no later encode step.
public enum Triage {
    public struct Malformed: Error, Equatable { public let why: String }

    private static let nullableString = #"{"type":["string","null"]}"#
    private static let pre = #"{"type":["object","null"],"additionalProperties":false,"required":["status","assignee"],"properties":{"status":{"type":"string"},"assignee":{"type":["string","null"]}}}"#
    /// `kindProposal` (spec L3-R §4). A static literal, not built from `Dimensions.all`, so the
    /// schema stays byte-stable for `triage-schema.json`; an unknown dimension is dropped when
    /// the proposal is registered instead of rejected by the CLI.
    private static let kindProposal = #"{"type":["object","null"],"additionalProperties":false,"required":["name","description","dimensions"],"properties":{"name":{"type":"string"},"description":{"type":"string"},"dimensions":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["dimension","weight"],"properties":{"dimension":{"type":"string"},"weight":{"type":"number"}}}}}}"#
    /// `visualRefs` (planning v2 §12, V-R3): the visuals a new task is built to match. Every op
    /// carries it (strict mode lists every property); only a `createTask`, in a round given a
    /// visuals catalogue, sets it.
    private static let visualRefs = #"{"type":["array","null"],"items":{"type":"object","additionalProperties":false,"required":["visualID","states"],"properties":{"visualID":{"type":"string"},"states":{"type":"array","items":{"type":"string"}}}}}"#
    /// `archRefs` (plan architecture view §5): the `fd-arch` entry keys a new task implements. Every
    /// op carries it (strict mode); only a `createTask` sets it.
    private static let archRefs = #"{"type":["array","null"],"items":{"type":"string"}}"#
    /// `estimateMinutes`: the minutes one coding agent needs from claim to close. Every op carries it
    /// (strict mode); a `createTask` or `followUp` sets it, and an `editTask` may inside `set`.
    private static let estimateMinutes = #"{"type":["integer","null"]}"#
    /// A probe, as a strict-mode model writes it: `env` or `command` (the other null). Decoding
    /// reads an object with both null as no probe.
    private static let needProbe = #"{"type":["object","null"],"additionalProperties":false,"required":["env","command","timeout_s"],"properties":{"env":{"type":["string","null"]},"command":{"type":["string","null"]},"timeout_s":{"type":["integer","null"]}}}"#
    /// `need`: set when a new task is something only a person can provide. Every op carries it
    /// (strict mode); only a `createTask` sets it. `met` is not here: models never set it.
    private static let need = """
    {"type":["object","null"],"additionalProperties":false,"required":["kind","source","evidence","probe","any_of"],
     "properties":{"kind":{"type":"string","enum":["credential","infra","access","approval","outbound","signoff"]},
                   "source":{"type":"string","enum":["declared","inferred","blocked"]},
                   "evidence":{"type":["string","null"]},"probe":\(needProbe),
                   "any_of":{"type":["array","null"],"items":{"type":"object","additionalProperties":false,"required":["label","probe"],
                                                              "properties":{"label":{"type":"string"},"probe":\(needProbe)}}}}}
    """
    /// One op's schema — also every op inside a polish-family patch (`RoundSchemas.patch`).
    static let op = """
    {"type":"object","additionalProperties":false,
     "required":["op","tempId","title","type","priority","description","acceptance","labels","from","to","kind","id","set","pre","delivery","reason","of","taskKind","kindProposal","visualRefs","archRefs","estimateMinutes","need"],
     "properties":{
      "op":{"type":"string","enum":["createTask","addEdge","editTask","reopen","followUp"]},
      "tempId":\(nullableString),"title":\(nullableString),"type":\(nullableString),
      "priority":{"type":["integer","null"]},"description":\(nullableString),"acceptance":\(nullableString),
      "labels":{"type":["array","null"],"items":{"type":"string"}},
      "from":\(nullableString),"to":\(nullableString),
      "kind":{"type":["string","null"],"enum":["blocks","related","parent-child",null]},
      "id":\(nullableString),
      "set":{"type":["object","null"],"additionalProperties":false,"required":["title","description","acceptance","priority","estimateMinutes"],
             "properties":{"title":\(nullableString),"description":\(nullableString),"acceptance":\(nullableString),"priority":{"type":["integer","null"]},"estimateMinutes":\(estimateMinutes)}},
      "pre":\(pre),
      "delivery":{"type":["object","null"],"additionalProperties":false,"required":["rating","reason"],
                  "properties":{"rating":{"type":"string","enum":["clarifying","scopeChange","invalidating"]},"reason":{"type":"string"}}},
      "reason":\(nullableString),"of":\(nullableString),
      "taskKind":\(nullableString),"kindProposal":\(kindProposal),"visualRefs":\(visualRefs),"archRefs":\(archRefs),"estimateMinutes":\(estimateMinutes),"need":\(need)}}
    """

    /// The `changeSet` object on its own — a nullable `{graphObservedAt, ops}` shape, `ops`
    /// items typed by `op` above. Exposed so `RoundSchemas.changeSet` (encode, polish) embeds
    /// exactly this fragment rather than a hand-copied twin that could drift from it.
    public static let changeSetSchemaFragment = """
    {"type":["object","null"],"additionalProperties":false,"required":["graphObservedAt","ops"],
                   "properties":{"graphObservedAt":{"type":"string"},"ops":{"type":"array","items":\(op)}}}
    """

    /// One clarifying question. `cost` is left out in P0: nothing reads it yet, and every field
    /// here must be in `required` for strict mode, so an unused one is a field the agent must
    /// invent a value for. Internal, not private: `ThreadActions.schemaJSON` embeds this exact
    /// fragment, so a thread's question and a triage question can't drift apart.
    static let questionItem = #"{"type":"object","additionalProperties":false,"required":["id","text","kind","options","recommended","allowOther"],"properties":{"id":{"type":"string"},"text":{"type":"string"},"kind":{"type":"string","enum":["single","multi","toggle","text"]},"options":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","label","detail"],"properties":{"id":{"type":"string"},"label":{"type":"string"},"detail":{"type":["string","null"]}}}},"recommended":{"type":"array","items":{"type":"string"}},"allowOther":{"type":"boolean"}}}"#

    /// Strict-mode schema for both `codex exec --output-schema` and `claude --json-schema`:
    /// every object declares `additionalProperties: false` and lists every property in
    /// `required`, with optional values typed `[<type>, "null"]` instead of simply omitted —
    /// omitting a key from `required` is what both CLIs reject as non-strict.
    public static let schemaJSON = """
    {"type":"object","additionalProperties":false,
     "required":["kind","questions","preset","reason","changeSet"],
     "properties":{
      "kind":{"type":"string","enum":["questions","recommendation"]},
      "questions":{"type":["array","null"],"items":\(questionItem)},
      "preset":{"type":["string","null"],"enum":["singleTask","sketch","featurePlan","fullPlan",null]},
      "reason":\(nullableString),
      "changeSet":\(changeSetSchemaFragment)}}
    """

    /// A question item as the agent sends it: an object, or a bare string from an older prompt
    /// or a stored fixture. Ids of a bare string are assigned by `normalize`, by position.
    /// The object path is lenient on purpose: strict decoding would turn one off-schema field
    /// (an invented kind, a missing list) into `Malformed` and stall triage, when the person
    /// could still have answered the question as text. Only an item with no text is dropped,
    /// since there is nothing to ask.
    private struct WireQuestion: Decodable {
        let question: StructuredQuestion?

        private enum Keys: String, CodingKey { case id, text, kind, options, recommended, allowOther }
        private struct Opt: Decodable {
            let id: String?
            let label: String?
            let detail: String?
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Keys2.self)
                id = try? c.decodeIfPresent(String.self, forKey: .id)
                label = try? c.decodeIfPresent(String.self, forKey: .label)
                detail = try? c.decodeIfPresent(String.self, forKey: .detail)
            }
            enum Keys2: String, CodingKey { case id, label, detail }
        }

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let s = try? single.decode(String.self) {
                question = s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .text(id: "", s)
                return
            }
            let c = try decoder.container(keyedBy: Keys.self)
            let text = ((try? c.decodeIfPresent(String.self, forKey: .text)) ?? nil) ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { question = nil; return }
            let kindRaw = ((try? c.decodeIfPresent(String.self, forKey: .kind)) ?? nil) ?? ""
            let opts = ((try? c.decodeIfPresent([Opt].self, forKey: .options)) ?? nil) ?? []
            question = StructuredQuestion(
                id: ((try? c.decodeIfPresent(String.self, forKey: .id)) ?? nil) ?? "",
                text: text,
                kind: StructuredQuestion.Kind(rawValue: kindRaw) ?? .text,
                // An option with no label has nothing to show, so it is dropped, not shown blank.
                options: opts.compactMap { o in
                    guard let label = o.label, !label.isEmpty else { return nil }
                    return .init(id: o.id ?? "", label: label, detail: o.detail)
                },
                recommended: ((try? c.decodeIfPresent([String].self, forKey: .recommended)) ?? nil) ?? [],
                allowOther: ((try? c.decodeIfPresent(Bool.self, forKey: .allowOther)) ?? nil) ?? false)
        }
    }

    private struct Wire: Decodable {
        let kind: String
        let questions: [WireQuestion]?
        let preset: Preset?
        let reason: String?
        let changeSet: ChangeSet?
    }

    public static func decode(_ data: Data) throws -> TriageResult {
        let w: Wire
        do { w = try IntakeJSON.decoder.decode(Wire.self, from: data) }
        catch { throw Malformed(why: "not triage JSON: \(error)") }
        switch w.kind {
        case "questions":
            guard let q = w.questions, !q.isEmpty else { throw Malformed(why: "questions kind with no questions") }
            let kept = q.compactMap(\.question)
            guard !kept.isEmpty else { throw Malformed(why: "questions kind with no usable questions") }
            return .questions(normalize(kept))
        case "recommendation":
            guard let p = w.preset, let r = w.reason else { throw Malformed(why: "recommendation without preset/reason") }
            return .recommendation(preset: p, reason: r, changeSet: w.changeSet)
        default:
            throw Malformed(why: "unknown kind \(w.kind)")
        }
    }

    /// Makes an agent's questions safe to render and answer. Duplicate ids would make two
    /// questions share one answer; a choice question with no real choice would show an
    /// unanswerable picker, so it degrades to free text and keeps its options as hints.
    public static func normalize(_ raw: [StructuredQuestion]) -> [StructuredQuestion] {
        // Every member of a duplicate group is renumbered, not just the later ones: which of two
        // same-id questions the answer belongs to is exactly what a duplicate leaves unknowable.
        let questionIDs = renumbered(raw.map(\.id), prefix: "q")
        return raw.enumerated().map { index, original in
            var q = original
            q.id = questionIDs[index]
            let optionIDs = renumbered(q.options.map(\.id), prefix: "o")
            q.options = zip(q.options, optionIDs).map { option, id in
                var o = option
                o.id = id
                return o
            }
            let valid = Set(q.options.map(\.id))
            q.recommended = q.recommended.filter { valid.contains($0) }
            let malformed: Bool
            switch q.kind {
            case .single, .multi: malformed = q.options.count < 2
            case .toggle: malformed = q.options.count != 1
            case .text: malformed = false
            }
            if malformed {
                if !q.options.isEmpty { q.text += " (e.g. \(q.options.map(\.label).joined(separator: ", ")))" }
                q.kind = .text
            }
            if q.kind == .text { q.options = []; q.recommended = [] }
            if q.kind == .single || q.kind == .multi { q.allowOther = true }
            return q
        }
    }

    /// Ids with any empty or repeated one replaced by `<prefix><position>`. A positional id that
    /// lands on a kept id is bumped, so the result is always unique.
    private static func renumbered(_ ids: [String], prefix: String) -> [String] {
        var counts: [String: Int] = [:]
        for id in ids { counts[id, default: 0] += 1 }
        var used = Set(ids.filter { !$0.isEmpty && counts[$0] == 1 })
        return ids.enumerated().map { index, id in
            if !id.isEmpty, counts[id] == 1 { return id }
            var n = index + 1
            while used.contains("\(prefix)\(n)") { n += 1 }
            used.insert("\(prefix)\(n)")
            return "\(prefix)\(n)"
        }
    }

    /// The graph's JSON shape, explained once. `RoundPrompts` reuses this verbatim wherever
    /// a round reads the live graph, so a drafter or reviewer is told the exact same thing
    /// triage was — never a second, possibly-drifting description of the same JSON.
    public static func graphShapeText(graphFile: String) -> String {
        """
        \(graphFile) is a JSON snapshot shaped:
        `{"tasks": {"<id>": {"id","title","status","assignee"?,"updatedAt"?,"labels"}}, \
        "edges": [{"dependent": "<id>", "dependency": "<id>"}]}`. An edge's `dependent` \
        depends on its `dependency` — that is, `dependent` is `from` and `dependency` is \
        `to`. A task with no `assignee` key has no assignee; when you copy its `pre` \
        precondition, use `"assignee": null` for it — never an empty string, and never
        omit the key.
        """
    }

    /// The change-set rules (spec §4). `RoundPrompts.encode`/`polish`/`freshEyes`/`dedup`
    /// reuse this verbatim — they all produce the same change-set shape triage does at Single-task
    /// fidelity, so a second wording of the same rules is a second place for them to drift.
    public static func changeSetRulesText(observedAt: Date, kinds: [TaskKind] = [],
                                          calibration: EstimateCalibration? = nil) -> String {
        """
        Change-set rules, whenever you return a change set:
        - Set `changeSet.graphObservedAt` to exactly "\(IntakeJSON.string(from: observedAt))"
          — the moment FD read the graph, not your own clock.
        - Reference a task you are creating in this same change set as `new:<tempId>` (never
          a bare tempId), everywhere another op needs to point at it.
        - Edge direction is `from` depends on `to`: `{"from": A, "to": B}` means A cannot
          proceed until B is done.
        - For every existing task an op touches, copy its `pre` precondition (status and
          assignee) exactly as read from the graph — FD uses it to detect drift before
          release.
        - Rate every edit to a task that is `in_progress`: `clarifying` if it only affects
          understanding, `scopeChange` if it changes what is being delivered, or
          `invalidating` if it makes the task's current work moot — and give a reason for
          the rating.
        - For new work on a task that is already closed, use `op=followUp` — it creates a
          new task with a `related` edge to the closed one; never emit `createTask` plus a
          separate `addEdge` instead. Use `op=reopen` only when the closed work was itself
          wrong, and say why in its reason.
        - Before creating a task, check for duplicates against both open and closed tasks,
          not just open ones.
        \(estimateRuleText(calibration: calibration))

        Each op must fill in exactly the fields its kind needs, and set every other field
        to null:
        - `createTask`: `tempId`, `title`, `description` are required; `type`, `priority`,
          `acceptance`, and `labels` are optional (null falls back to `task` priority 2
          with no acceptance or labels); `estimateMinutes` is set as above. `priority` is 0
          (highest) to 4, and a `title` is at most 500 characters. A label uses only letters,
          digits, `-`, `_` and `:`, up to 50 characters: write `area-editor` or `area:editor`,
          never `area/editor` or `area editor`. The task tracker refuses anything else.
        - `addEdge`: `from`, `to`, and `kind` — `kind` is required, one of `blocks`,
          `related`, or `parent-child`.
        - `editTask`: `id`, `set` (a non-null object of the fields you are changing), and
          `pre`; also `delivery` when the task you are editing is `in_progress`.
        - `reopen`: `id`, `reason`, and `pre`.
        - `followUp`: `tempId`, `of`, `title`, `description`, `pre`, and `estimateMinutes`.
        - `visualRefs`: null keeps a task's references as they are (a new task then has none);
          `[]` drops them. Set them only as a visuals list below says.
        - `archRefs`: the same for the plan's architecture entries; set them only as an
          architecture list below says, otherwise null.

        \(needRulesText)
        """ + kindsRulesText(kinds)
    }

    /// The declare rules for human needs (needs spec §2), part of `changeSetRulesText` so every
    /// change-set round carries them. A need is a `createTask` with `need` set; the task depends
    /// on it through the same `from` depends on `to` edge every other dependency uses.
    public static let needRulesText = """
        Human needs — inputs only a person can provide:
        - For every task, ask what it needs from outside the repo and your own tools: a
          credential, infra, access, an approval, an outbound message, or a sign-off.
          Declare each one as a need: a `createTask` op with `need` set (`kind`, `source: declared`, and `probe`
          or `any_of` when a machine check exists). A need's own fields are `title` (an imperative
          saying what to provide), `description` (why it is needed and how to satisfy it), and
          `need`. Never put `need` on an ordinary task.
        - Link each task to its need with `addEdge` `from: <task>`, `to: "new:<needTempId>"`,
          `kind: blocks`: the task depends on the need. Reuse one need for every task that wants
          the same input, and reuse an existing need instead of declaring a duplicate.
        - `approval`, `outbound`, and `signoff` needs get no probe. For a credential, prefer an
          `env` probe. Use `any_of` when either of several inputs would do.
        - When only an end-to-end or sign-off criterion needs the outside input, split the task:
          the agent-doable part becomes its own task with no need, and the part that needs the
          input depends on the need.
        """

    /// What a finished task takes, as a clause: this project's measured median when `calibration`
    /// has one, else the built-in default (`EstimateScale.typicalMinutes`, `usualMinutes`).
    public static func estimateAnchor(calibration: EstimateCalibration?) -> String {
        calibration?.medianMinutes.map {
            "\(calibration?.machineWide == true ? "on this machine" : "in this project"), finished tasks took a median of \(Int($0.rounded())) minutes"
        }
            ?? "finished swarm tasks took a median of about \(EstimateScale.typicalMinutes) minutes, and most took "
            + "\(EstimateScale.usualMinutes.lowerBound)–\(EstimateScale.usualMinutes.upperBound)"
    }

    /// The `estimateMinutes` rule, one wording for every prompt that asks for an estimate. Stated as
    /// agent wall time because plans written without it came back in a person's working days (10 to
    /// 24 times what the swarm took). The anchor is this project's measured median when it has one
    /// (`EstimateCalibration.medianMinutes`), else the built-in `EstimateScale` default. Indented
    /// to sit in the rules' bullet list.
    public static func estimateRuleText(calibration: EstimateCalibration? = nil) -> String {
        let anchor = estimateAnchor(calibration: calibration)
        let range = ChangeSetValidator.estimateRange
        return """
        - Set `estimateMinutes` on every createTask and followUp, and use null on other ops. It is
          an agent wall-time ETA from task claim to task close:
          the minutes one coding agent takes, running unattended, from claiming the task to
          closing it, tests and verification included.
          It is not a person's time: count no human review, meetings or calendar waiting, and
          ignore any "Owner" or "Due" lines in the plan. An agent reads, edits and runs tests in
          minutes, so think in minutes. Measured anchor: \(anchor); a large UI or integration
          task can take about an hour. Give whole minutes, \(range.lowerBound)–\(range.upperBound). If you
          expect a task to take more than about 120 minutes, split it into smaller tasks instead.
        """
    }

    /// The project's kinds, for every round that creates tasks (spec L3-R §4). Empty when there
    /// are none, so a project without a registry gets exactly the rules it always had. Merged
    /// kinds are left out: a new task classified into one would only ever resolve to its target.
    public static func kindsRulesText(_ kinds: [TaskKind]) -> String {
        let live = kinds.filter(\.isLive)
        guard !live.isEmpty else { return "" }
        let list = live.map { "- `\($0.id.rawValue)` — \($0.name): \($0.description) (\($0.weightsText))" }
            .joined(separator: "\n")
        let dimensions = Dimensions.all.map(\.id).joined(separator: ", ")
        return """


        Task kinds. Classify every task a `createTask` op creates:
        - Set `taskKind` to the id of the kind below that fits it best.
        - When none fits, set `taskKind` to null and fill `kindProposal`: a short `name`, a \
        one-line `description`, and `dimensions` as `[{"dimension": <id>, "weight": 0 to 1}]` over \
        these dimensions: \(dimensions).
        - Every other op sets both `taskKind` and `kindProposal` to null.
        \(list)
        """
    }

    /// The opening triage turn: intent plus the read-only files to consult, the fidelity
    /// presets to choose among, and the change-set rules to follow if it encodes now.
    /// `observedAt` is FD's own clock, not the agent's — it owns `graphObservedAt` because
    /// that timestamp is what release drift-checks against, and an agent's clock can be
    /// off or absent in a sandboxed harness.
    ///
    /// `agentsFile`/`readmeFile` are nil when the project has no such file: listing a path
    /// that does not exist sends the agent to read it, and a failed read is a wasted tool
    /// call at best and a triage that stalls on "where are the instructions?" at worst.
    public static func initialPrompt(
        intent: String, graphFile: String, triageFile: String, agentsFile: String?, readmeFile: String?,
        observedAt: Date, kinds: [TaskKind] = []
    ) -> String {
        var files = """
        - Live task graph: \(graphFile)
        - Current triage view: \(triageFile)
        """
        if let agentsFile {
            files += "\n- Project agent instructions: \(agentsFile)"
        }
        if let readmeFile {
            files += "\n- Project README: \(readmeFile)"
        }
        return AgentVocabulary.closing("""
        You are triaging one intent against this project's live task graph. Decide whether \
        you need more information, and if not, recommend a fidelity preset.

        Intent:
        \(intent)

        Read-only files:
        \(files)

        \(graphShapeText(graphFile: graphFile))

        Rules:
        - You are read-only. Never run a `br` command that writes (create, update, dep, or
          any other mutating verb) — FD is the only writer. You may run `br list`, `br show`,
          `br graph`, and `br ready`. `bv` is not available to you; the graph file above is
          already the read you'd use it for.
        - Nail the scope down before you recommend anything. Ask as many clarifying
          questions as it takes: what is in and out of scope, what done looks like, the
          constraints, and every ambiguity you would otherwise settle by guessing. Ask
          rather than assume. Leave out only a question the intent or the files above
          already answer.
        - Ask each question as a choice when you can. Prefer kind `single` or `multi` with 2 to 5
          short options, and name your pick in `recommended` (option ids) when there is a sensible
          default. Use `toggle`, with exactly one option, for a yes or no about one thing. Use
          `text` only for an answer no list could cover. Number question ids `q1`, `q2` and so on,
          and give options short slug ids. Leave `recommended` empty when you have no pick.

        Choose one of four fidelity presets:
        - Single task: no drafting or refinement — you encode the change set yourself in one pass.
        - Sketch: one drafter, then up to two reviewer refinement rounds.
        - Feature plan: two drafters synthesize, then up to three refinement rounds and up to
          two polish rounds.
        - Full plan: four drafters (arbiter, realist, coverage, stress-test) synthesize, then
          up to five refinement rounds, then up to six polish rounds plus a fresh-eyes round
          and a dedup round.

        If you recommend Single-task fidelity, also return the full change set now — Single task has no
        later encode step, so this is the only chance to produce it.

        \(changeSetRulesText(observedAt: observedAt, kinds: kinds))

        Return only JSON matching the provided schema. Do not write prose.
        """)
    }

    /// The follow-up turn once the human has answered triage's clarifying questions:
    /// restates the Q&A and asks for the recommendation triage withheld — or for more
    /// questions, when the answers leave the scope unsettled. Each `questions` reply is
    /// another exchange the human answers, so triage may ask for as many rounds as it needs.
    public static func answersPrompt(questions: [String], answers: [String]) -> String {
        let qa = zip(questions, answers)
            .map { "Q: \($0)\nA: \($1)" }
            .joined(separator: "\n\n")
        return AgentVocabulary.closing("""
        Here are your questions and the answers you asked for:

        \(qa)

        If these answers leave the scope unsettled, or raise something new, ask your
        follow-up questions now (kind=questions). Otherwise return your recommendation: a
        preset, a one-sentence reason, and — if you recommend Single-task fidelity — the full
        change set. Follow the same change-set rules as before.
        """)
    }

    /// The single automatic retry after a change set fails validation (spec §11): resumes
    /// the same session, lists what was wrong, and asks for the whole change set again —
    /// not a patch, since FD re-validates the reply from scratch. Re-states
    /// `graphObservedAt` because the graph file may have been re-read since the first turn.
    public static func correctionPrompt(errors: [ValidationError], observedAt: Date) -> String {
        let list = errors.map { "- \($0.message)" }.joined(separator: "\n")
        return AgentVocabulary.closing("""
        Your change set failed validation:
        \(list)

        Return your recommendation again as JSON matching the schema, with a corrected, \
        complete change set that fixes every error above. Follow the same change-set rules \
        as before. Set changeSet.graphObservedAt to exactly "\(IntakeJSON.string(from: observedAt))".
        """)
    }

    /// Forces a Single-task-fidelity encode regardless of what triage would otherwise recommend —
    /// used when the human picks Single task over triage's own recommendation. Carries its own
    /// `graphObservedAt` instruction because it can start a fresh session (unlike
    /// `answersPrompt`, which resumes the session `initialPrompt` already gave it to).
    public static func encodeNowPrompt(observedAt: Date) -> String {
        AgentVocabulary.closing("""
        Encode this intent now at Single-task fidelity as a single pass, regardless of your \
        recommended preset; return kind=recommendation, preset=singleTask with the full changeSet. \
        Set changeSet.graphObservedAt to exactly "\(IntakeJSON.string(from: observedAt))".
        """)
    }
}
