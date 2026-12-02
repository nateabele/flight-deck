import FleetKit
import Foundation

/// Why a Flight Control command was refused, in a sentence a person can act on. The Mac answers
/// with a bare code (`FleetCommand`'s intake ops answer `err` and nothing else); the phone words
/// them in its own UI and this is the command line's copy. Every code the Mac's intake and
/// swarm handlers can return is here, plus the few the CLI reports itself.
enum IntakeRefusal {
    static func sentence(code: String, message: String?, project: String? = nil) -> String {
        // `refused: <sentence>`: the Mac already worded it (`RoundsRefusal`), so say it as it came.
        if code.hasPrefix(RoundsRefusal.prefix) { return String(code.dropFirst(RoundsRefusal.prefix.count)) }
        if let known = known[code] { return known.replacingOccurrences(of: "{project}", with: project ?? "this project") }
        if let message, !message.isEmpty { return message }
        return "Flight Deck refused (\(code))."
    }

    /// Every code, for the test that pins them all to a sentence.
    static var codes: [String] { known.keys.sorted() }

    private static let known: [String: String] = [
        "unknown_intake": "Flight Deck has no such intake.",
        "unknown_project": "Flight Deck has no such project open.",
        "no_flight_control": "Flight Control is off for {project}. Turn it on in the project's settings first.",
        "intake_moved_on": "The intake is not in a state that takes this any more; it has moved on.",
        "not_allowed": "The intake's transport does not allow that right now.",
        "unknown_command": "Flight Deck does not know that transport command.",
        "unknown_mode": "Flight Deck does not know that default play mode.",
        "unknown_preset": "Flight Deck does not know that fidelity, or it cannot be started this way.",
        "no_agents": "No signed-in agent can run the rounds for that fidelity.",
        "rounds_changed": "The rounds changed on the Mac since they were read. Read the intake again and retry.",
        "invalid_config": "Those rounds are not a configuration Flight Deck accepts.",
        "unknown_kind": "Flight Deck does not know that kind of note.",
        "empty_note": "A note of that kind needs words.",
        "unknown_checkpoint": "The plan has no such checkpoint.",
        "unknown_block": "That checkpoint's plan has no such block.",
        "note_consumed": "A round has already read that note, so it can no longer be changed or removed.",
        "stale_questions": "Those questions are no longer open: the round moved on or was replaced. Read the intake again.",
        "not_awaiting_answers": "The intake is not waiting for answers.",
        "unknown_question": "The answers do not match the open questions.",
        "invalid_answer": "An answer is incomplete or names an option the question does not have.",
        "empty_message": "A message needs words.",
        "empty_intent": "An intake needs an intent: say what you want done.",
        "unknown_thread": "The intake has no such thread.",
        "thread_resolved": "That thread is resolved and takes no more messages.",
        "no_agent": "The intake has no agent to open a thread with yet.",
        "write_failed": "Flight Deck could not write the command to disk.",
        "unknown_diff": "That thread has no such diff.",
        "diff_stale": "A newer round left that diff unable to apply, so accepting it would be a guess.",
        "diff_decided": "That diff was already decided the other way.",
        "already_accepted": "That diff was already accepted and is waiting to land; it can no longer be rejected.",
        "unknown_op": "The review has no such task.",
        "unknown_action": "Flight Deck does not know that review action. If it is an old version, update it.",
        "release_blocked": "The release gate is shut.",
        "review_unavailable": "Flight Deck could not read the task graph to check the review, so it cannot say whether the plan can be released.",
        "not_blocked": "That task is not blocked, or its block changed since it was read.",
        "no_swarm": "There is no swarm in {project} to pause, resume or stop.",
        "out_of_scope": "This terminal is not allowed to do that. Widen the command-line scope in Preferences, Devices.",
        "unhandled": "Flight Deck cannot do that.",
        // Starting a swarm.
        "not_released": "That intake has not been released, so it has no tasks to run.",
        "bad_option": "A cap must be a number from 1 to 16, and a pool cap must name a pool listed by swarm options.",
        "already_running": "That project already has a swarm that is not stopped. Stop it first, or resume it.",
        "not_ready": "Flight Control routing is not connected yet. Try again in a moment.",
        "tasks_unreadable": "Flight Deck could not read the project's tasks.",
        "no_tasks": "None of the tasks can run: they are unroutable or none is ready.",
        "launch_failed": "Flight Control could not start the swarm.",
        // Editing a review.
        "not_in_review": "That intake is not in review, so its tasks can't be edited.",
        "unknown_task": "That task is not in this plan.",
        "unknown_field": "That is not a field a task has.",
        "no_fields": "Name at least one field to change.",
        "not_editable": "That task or field can't be edited in review.",
        "empty_title": "A task needs a title.",
        "bad_estimate": "Give the estimate in whole minutes.",
        "cycle": "That dependency would make the plan go round in a circle.",
        "same_task": "A task can't depend on itself.",
        "duplicate_link": "That dependency is already in the plan.",
        "no_such_link": "There is no such dependency to remove.",
        "nothing_to_undo": "There is no review edit to undo.",
        "nothing_to_redo": "There is no undone review edit to redo.",
        "stale": "The review has changed since that edit, so it can't be undone.",
        // Discarding and archiving, and turning Flight Control on or off.
        "release_in_progress": "That intake is being released; wait for it to finish.",
        "intake_released": "That intake is released; archive it instead of discarding it.",
        "round_running": "A round is running; pass --yes to stop it and archive.",
        "flight_control_setup_failed": "Flight Control setup failed.",
        // The CLI's own.
        "unsupported": "This Flight Deck is too old for that. Update it.",
        "gone": "That intake is gone from Flight Deck's list.",
        "unexpected_reply": "Flight Deck sent a reply this command does not understand.",
    ]
}

/// Why `--answer QUESTION=VALUE` (or `--field`) did not make an answer.
struct AnswerProblem: Error, Equatable {
    let message: String
}

/// `--answer QUESTION=VALUE` for the clarifying questions of a triage round or of an ask thread
/// turn, as the phone's chooser builds `WireStructuredAnswer`s. The Mac refuses a set that is
/// not exactly one answer per presented question, so this builds the whole set or says why not.
enum StructuredAnswers {
    static func build(_ questions: [WireStructuredQuestion], given: [String], recommended: Bool) -> Result<[WireStructuredAnswer], AnswerProblem> {
        var values: [String: String] = [:]
        for pair in given {
            let (id, value) = split(pair)
            guard questions.contains(where: { $0.id == id }) else {
                return .failure(AnswerProblem(message: "no open question \"\(id)\" (\(questions.map(\.id).joined(separator: ", ")))"))
            }
            guard values[id] == nil else { return .failure(AnswerProblem(message: "question \(id) is answered twice")) }
            values[id] = value
        }
        var answers: [WireStructuredAnswer] = []
        for question in questions {
            guard let value = values[question.id] else {
                guard recommended, question.kind != "text" || !question.recommended.isEmpty else {
                    return .failure(AnswerProblem(message: "question \(question.id) (\(question.text)) needs an answer: --answer \(question.id)=VALUE"
                                                  + (question.kind == "text" ? "" : ", or --recommended")))
                }
                answers.append(WireStructuredAnswer(questionID: question.id, selected: question.recommended))
                continue
            }
            switch answer(question, value) {
            case .success(let answer): answers.append(answer)
            case .failure(let problem): return .failure(problem)
            }
        }
        return .success(answers)
    }

    private static func answer(_ q: WireStructuredQuestion, _ value: String) -> Result<WireStructuredAnswer, AnswerProblem> {
        let options = q.options.map { "\($0.id) (\($0.label))" }.joined(separator: ", ")
        func option(_ word: String) -> WireOption? {
            q.options.first { $0.id.lowercased() == word.lowercased() } ?? q.options.first { $0.label.lowercased() == word.lowercased() }
        }
        switch q.kind {
        case "text":
            return .success(WireStructuredAnswer(questionID: q.id, other: value))
        case "toggle":
            // The toggle's one option being selected means Yes; nothing selected is No.
            guard let on = truth(value) else { return .failure(AnswerProblem(message: "question \(q.id) is yes or no, got \"\(value)\"")) }
            return .success(WireStructuredAnswer(questionID: q.id, selected: on ? q.options.prefix(1).map(\.id) : []))
        case "multi":
            var selected: [String] = []
            var other: String?
            let words = value.lowercased() == "none" || value.isEmpty ? [] : value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            for word in words {
                if let text = otherText(word), q.allowOther { other = text; continue }
                guard let found = option(word) else {
                    return .failure(AnswerProblem(message: "question \(q.id) has no option \"\(word)\" (\(options))"))
                }
                if !selected.contains(found.id) { selected.append(found.id) }
            }
            return .success(WireStructuredAnswer(questionID: q.id, selected: selected, other: other))
        default:
            // `single`, and any kind a newer Mac invents, answered as one choice.
            if let text = otherText(value), q.allowOther { return .success(WireStructuredAnswer(questionID: q.id, other: text)) }
            guard let found = option(value) else {
                let more = q.allowOther ? ", or other:TEXT" : ""
                return .failure(AnswerProblem(message: "question \(q.id) has no option \"\(value)\" (\(options)\(more))"))
            }
            return .success(WireStructuredAnswer(questionID: q.id, selected: [found.id]))
        }
    }

    fileprivate static func split(_ pair: String) -> (String, String) {
        guard let eq = pair.firstIndex(of: "=") else { return (pair, "") }
        return (String(pair[..<eq]), String(pair[pair.index(after: eq)...]))
    }

    fileprivate static func truth(_ word: String) -> Bool? {
        switch word.lowercased() {
        case "yes", "y", "true", "on", "1": true
        case "no", "n", "false", "off", "0": false
        default: nil
        }
    }

    private static func otherText(_ word: String) -> String? {
        word.lowercased().hasPrefix("other:") ? String(word.dropFirst("other:".count)).trimmingCharacters(in: .whitespaces) : nil
    }
}

/// `--field FIELD=VALUE` for a blocked swarm agent's form, as the phone's blocker card builds
/// `answers` by field id: a choice's option, a multi's options, a check's `"true"` (or none), a
/// text's value.
enum BlockerAnswers {
    static func build(_ blocker: WireTaskBlocker, given: [String]) -> Result<[String: [String]], AnswerProblem> {
        guard let fields = blocker.fields else {
            return given.isEmpty ? .success([:]) : .failure(AnswerProblem(message: "\(blocker.agentName) asked in words only, with no form: answer with --note"))
        }
        var answers: [String: [String]] = [:]
        for pair in given {
            let (key, value) = StructuredAnswers.split(pair)
            guard let field = fields.first(where: { $0.id == key }) ?? fields.first(where: { $0.label.lowercased() == key.lowercased() }) else {
                return .failure(AnswerProblem(message: "the form has no field \"\(key)\" (\(fields.map(\.id).joined(separator: ", ")))"))
            }
            guard answers[field.id] == nil else { return .failure(AnswerProblem(message: "field \(field.id) is answered twice")) }
            func option(_ word: String) -> String? { field.options.first { $0.lowercased() == word.lowercased() } }
            switch field.kind {
            case "choice":
                guard let found = option(value) else { return .failure(optionProblem(field, value)) }
                answers[field.id] = [found]
            case "multi":
                var found: [String] = []
                for word in value.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                    guard let one = option(word) else { return .failure(optionProblem(field, word)) }
                    found.append(one)
                }
                answers[field.id] = found
            case "check":
                guard let on = StructuredAnswers.truth(value) else { return .failure(AnswerProblem(message: "field \(field.id) is yes or no, got \"\(value)\"")) }
                if on { answers[field.id] = ["true"] }
            default:
                answers[field.id] = [value]
            }
        }
        return .success(answers)
    }

    private static func optionProblem(_ field: WireBlockerField, _ word: String) -> AnswerProblem {
        AnswerProblem(message: "field \(field.id) has no option \"\(word)\" (\(field.options.joined(separator: ", ")))")
    }
}

/// Everything the Flight Control verbs print for a human, as strings, and the JSON shapes that
/// are theirs rather than the wire's own.
enum IntakeOutput {
    /// `ls --json`: one project with its Flight Control state. `flightControl` is false while
    /// the project has no intake list at all, which is how the wire says the feature is off.
    struct ProjectRow: Encodable {
        let id: UUID
        let name: String
        let path: String
        let flightControl: Bool
        let canCreateIntake: Bool?
        let swarm: WireSwarm?
        let intakes: [WireIntakeSummary]

        init(_ project: WireProject) {
            id = project.id; name = project.name; path = project.path
            flightControl = project.intakes != nil
            canCreateIntake = project.canCreateIntake
            swarm = project.swarm
            intakes = project.intakes ?? []
        }
    }

    struct Created: Encodable { let id: UUID; let project: UUID }
    struct Opened: Encodable { let thread: UUID }
    struct Failure: Encodable { let ok = false; let code: String; let error: String }

    static func waitingFor(_ states: [String], _ attention: Bool) -> String {
        let parts = (states.isEmpty ? [] : ["to reach " + states.joined(separator: " or ")]) + (attention ? ["to need you"] : [])
        return parts.joined(separator: " or ")
    }

    /// A task by the name a person sees: its shown id and title.
    static func taskName(_ task: WireReviewTask) -> String { "\(task.shownID ?? task.id) \"\(task.title)\"" }

    static func diffTitle(_ diff: WirePendingDiff) -> String {
        "\(diff.state): \(oneLine(diff.old, 40)) -> \(oneLine(diff.new, 40))"
    }

    // MARK: ls

    static func list(_ projects: [WireProject]) -> String {
        guard !projects.isEmpty else { return "no projects" }
        return projects.map(block).joined(separator: "\n\n")
    }

    private static func block(_ project: WireProject) -> String {
        guard let intakes = project.intakes else { return "\(project.name): Flight Control off" }
        var head = "\(project.name): Flight Control on"
        head += project.canCreateIntake == true ? " · new intakes: yes" : " · new intakes: no (this Flight Deck is too old)"
        if let swarm = project.swarm { head += " · swarm \(swarm.state): \(swarm.summary)" }
        guard !intakes.isEmpty else { return head + "\n  (no intakes)" }
        var rows = [["ID", "STATE", "ATTENTION", "NOW", "TASKS", "AGENTS", "TITLE"]]
        for intake in intakes.sorted(by: { $0.createdAt > $1.createdAt }) {
            rows.append([
                String(intake.id.uuidString.prefix(8)), stateCell(intake), attention(intake), intake.now ?? "-",
                intake.releasedTaskCount.map(String.init) ?? "-",
                intake.agentsTotal.map { "\(intake.agentsDone ?? 0)/\($0)" } ?? "-", intake.title,
            ])
        }
        return head + "\n" + CLIOutput.columns(rows).split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    }

    /// `ls`'s STATE cell: the raw state, then for a released intake where its tasks stand ("released ·
    /// Executing 1/3"). Appended rather than a column of its own, so every other row keeps its columns.
    private static func stateCell(_ intake: WireIntakeSummary) -> String {
        guard let word = WireIntakeSummary.executionWord(intake.execution) else { return intake.state }
        var cell = "\(intake.state) · \(word)"
        if intake.execution != "completed", let done = intake.releasedTasksDone, let total = intake.releasedTaskCount { cell += " \(done)/\(total)" }
        return cell
    }

    /// `show`'s status row: `statusWord` (Executing, Blocked, Completed, a partial release's warning kept)
    /// with how many tasks are closed.
    private static func status(_ intake: WireIntakeSummary) -> String? {
        guard let word = intake.statusWord else { return nil }
        guard intake.execution != "completed", let done = intake.releasedTasksDone, let total = intake.releasedTaskCount else { return word }
        return word + " · \(done) of \(total) tasks done" + (intake.waitingOn.map { " · waiting on \($0)" } ?? "")
    }

    private static func attention(_ intake: WireIntakeSummary) -> String {
        guard intake.needsAttention else { return "-" }
        if let halt = intake.haltKind { return halt }
        if let count = intake.questionCount, count > 0 { return "\(count) question\(count == 1 ? "" : "s")" }
        return "yes"
    }

    // MARK: show

    static func detail(_ d: WireIntakeDetail, project: String?) -> String {
        var lines = [d.summary.title, ""]
        func row(_ name: String, _ value: String?) { if let value, !value.isEmpty { lines.append(name.padding(toLength: 10, withPad: " ", startingAt: 0) + value) } }
        row("id", d.summary.id.uuidString)
        row("project", project)
        row("state", d.summary.state + (d.summary.needsAttention ? "  (needs you)" : ""))
        row("status", status(d.summary))
        row("fidelity", d.summary.preset.map(presetName))
        row("now", d.summary.now)
        row("intent", d.intent)
        if let halt = d.halted {
            row("halted", "\(halt.title): \(halt.reason)")
            row("what now", halt.whatToDo)
            row("can", halt.actions.isEmpty ? nil : halt.actions.joined(separator: ", "))
        }
        if let failure = d.failure { row("failure", failure.reason) }
        if d.pendingNotes > 0 { row("notes", "\(d.pendingNotes) waiting for the next round") }
        if let board = d.board {
            row("board", "\(board.nowName) · stops at \(board.stopsAt) · default play \(IntakeArguments.kebab(board.defaultPlay))")
            if let controls = board.controls { row("tape", controls.enabled.map(IntakeArguments.kebab).joined(separator: ", ")) }
        }
        if !d.agents.isEmpty {
            lines += ["", "Agents:"]
            for agent in d.agents { lines.append("  \(agent.glyph.padding(toLength: 9, withPad: " ", startingAt: 0)) \(agent.role) · \(agent.identity)" + (agent.headline.map { " — \($0)" } ?? "")) }
        }
        if let q = d.questions, let open = q.structured, !open.isEmpty {
            lines += ["", "Open questions (answer with: flightdeck intake answer ID --answer QUESTION=VALUE):"]
            lines += questions(open)
        } else if let q = d.questions, let open = q.open, !open.isEmpty {
            lines += ["", "Open questions:"] + open.map { "  - \($0)" }
        }
        if let choice = d.choice, let presets = choice.presets, d.summary.state == "awaitingChoice" || d.summary.state == "parked" {
            lines += ["", "Choose a fidelity (flightdeck intake choose ID FIDELITY):"]
            for p in presets { lines.append("  \(presetName(p.preset))" + (p.preset == choice.recommended ? "  (recommended)" : "")) }
            if let why = choice.reason { lines.append("  " + why) }
        }
        if !d.rounds.isEmpty {
            lines += ["", "Rounds:"]
            for r in d.rounds { lines.append("  \(r.name) · \(r.outcome) · +\(r.linesAdded) -\(r.linesRemoved)" + (r.changeCount.map { " · \($0) changes" } ?? "")) }
        }
        let can = [("steer", d.steer), ("choose", d.choose), ("answer", d.structuredQuestions), ("rounds", d.editRounds),
                   ("threads", d.threads), ("retry", d.retry), ("review", d.review), ("reply", d.blockerReply)]
            .filter { $0.1 == true }.map(\.0)
        if !can.isEmpty { lines += ["", "This Flight Deck takes from the command line: " + can.joined(separator: ", ")] }
        return lines.joined(separator: "\n")
    }

    static func questions(_ open: [WireStructuredQuestion]) -> [String] {
        open.flatMap { q -> [String] in
            var lines = ["  \(q.id) [\(q.kind)] \(q.text)"]
            for o in q.options {
                lines.append("      \(o.id): \(o.label)" + (q.recommended.contains(o.id) ? "  (recommended)" : "") + (o.detail.map { " — \($0)" } ?? ""))
            }
            if q.allowOther { lines.append("      other:TEXT") }
            return lines
        }
    }

    static func presetName(_ raw: String) -> String {
        switch raw {
        case IntakeArguments.singleTaskPreset: "single-task"
        default: IntakeArguments.kebab(raw)
        }
    }

    // MARK: plan, review, threads

    static func plan(_ plan: WireIntakePlan) -> String {
        var lines = ["# checkpoint \(plan.checkpoint) · \(plan.roundName)", "", plan.markdown]
        let pending = plan.notes.filter { !$0.consumed }
        if !pending.isEmpty {
            lines += ["", "Notes waiting for the next round:"]
            lines += pending.map { "  \($0.id.uuidString)  \($0.kind): \(oneLine($0.text, 80))" }
        }
        if let threads = plan.threads, !threads.isEmpty { lines += ["", "Threads:", threadRows(threads)] }
        return lines.joined(separator: "\n")
    }

    static func threads(_ threads: [WireThreadSummary]) -> String {
        threads.isEmpty ? "no threads" : threadRows(threads)
    }

    private static func threadRows(_ threads: [WireThreadSummary]) -> String {
        CLIOutput.columns([["ID", "STATUS", "TURNS", "QUESTIONS", "DIFFS", "TITLE"]] + threads.map {
            [String($0.id.uuidString.prefix(8)), $0.status, String($0.counts.turns), String($0.counts.openQuestions),
             String($0.counts.pendingDiffs), $0.title]
        })
    }

    static func thread(_ page: WireThreadPage) -> String {
        var lines = ["\(page.thread.title)  [\(page.thread.status)]", ""]
        for turn in page.turns {
            if let you = turn.you { lines.append("you: \(you)") }
            if let answers = turn.answers, !answers.isEmpty { lines.append("you answered \(answers.count) question(s)") }
            if let reply = turn.reply { lines.append("agent: \(reply)") }
            for q in turn.questions ?? [] { lines += questions([q]) }
            for message in turn.errors { lines.append("error: \(message)") }
            lines.append("")
        }
        if !page.diffs.isEmpty {
            lines.append("Diffs:")
            lines += page.diffs.map { "  \($0.id.uuidString)  \(diffTitle($0))" }
        }
        return lines.joined(separator: "\n")
    }

    static func review(_ review: WireReleaseReview) -> String {
        var lines = ["\(review.state) · \(review.summary)" + (review.droppedLine.map { " · \($0)" } ?? "")]
        if review.state == "review" {
            lines.append(review.canRelease ? "Ready: \(review.releaseButton)." : "Cannot release yet" + (review.releaseHelp.map { ": \($0)" } ?? "."))
            if let refusal = review.exportRefusal { lines.append("Export refused: \(refusal)") }
        }
        if let eta = review.projectETA { lines.append("ETA ~\(eta.minutes)m (at best \(eta.floorMinutes)m, \(eta.cap) agents)") }
        if let progress = review.progress { lines.append(progress) }
        if let result = review.result, let error = result.error { lines.append("Release stopped: \(error)") }
        lines.append("")
        var rows = [["OP", "TASK", "ORIGIN", "WAVE", "EST", "STATUS", "TITLE"]]
        for t in review.tasks {
            rows.append([String(t.op), t.shownID ?? t.id, t.origin, t.wave.map { String($0 + 1) } ?? "-",
                         t.estimateMinutes.map { "~\($0)m" } ?? "-", status(t), t.title])
        }
        lines.append(CLIOutput.columns(rows))
        for t in review.tasks {
            guard let b = t.blocker else { continue }
            lines += ["", "\(taskName(t)) is blocked: \(b.agentName) says \(oneLine(b.summary, 120))"]
            for f in b.fields ?? [] {
                lines.append("  \(f.id) [\(f.kind)] \(f.label)" + (f.options.isEmpty ? "" : " (\(f.options.joined(separator: " | ")))"))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func status(_ t: WireReviewTask) -> String {
        if t.isDropped { return "dropped" }
        if t.blocker != nil { return "blocked: needs you" }
        if let drift = t.drift { return drift.kind + (drift.confirmed ? " (confirmed)" : "") }
        return t.status ?? "-"
    }

    private static func oneLine(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }
}
