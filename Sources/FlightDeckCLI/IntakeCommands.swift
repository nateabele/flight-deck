import FleetKit
import Foundation

/// What an intake verb needs from the `CLIRunner` around it, as closures so it is driven frame
/// by frame in a test with nothing else running (`InfraRunnerHooks`' reason).
struct IntakeRunnerHooks {
    var send: (FleetCommand) -> Int
    var request: (FleetRequest) -> Int
    /// Registers the handler for the frame(s) on `cid`.
    var expect: (_ cid: Int, _ handler: @escaping (ServerFrame) -> Void) -> Void
    /// Calls back after every event and snapshot from now on, for `wait`.
    var watch: (_ changed: @escaping () -> Void) -> Void
    var fleet: () -> FleetSnapshot
    var out: (String) -> Void
    var err: (String) -> Void
    var finish: (Int32) -> Void
    var schedule: (TimeInterval, @escaping () -> Void) -> Void
    /// A file's bytes, for `--config FILE`.
    var readFile: (String) -> Data? = { FileManager.default.contents(atPath: $0) }
}

/// One `flightdeck intake` verb, or `swarm pause|resume|ls`, from request to exit.
///
/// Exit statuses: 0 done; 1 refused by Flight Deck, one sentence on stderr (and the code in the
/// JSON on stdout under `--json`); 2 a usage error, which includes a name that matches nothing
/// or several things; 124 `wait` timed out.
///
/// Every command answers `ack` once the Mac has dispatched it, which is not the same as done:
/// the effect shows in the intake's state, which `wait` follows.
final class IntakeCommandRunner {
    /// A command the Mac will refuse is cheaper to refuse here, with the reason, but only the
    /// Mac knows what it can do: so what is checked here is only what a read already holds.
    private let wantsJSON: Bool
    private let askedJSON: Bool
    private let cwd: String
    private let hooks: IntakeRunnerHooks
    private var commandToken = UUID()
    private var done = false

    init(wantsJSON: Bool, askedJSON: Bool, cwd: String, hooks: IntakeRunnerHooks) {
        self.wantsJSON = wantsJSON
        self.askedJSON = askedJSON
        self.cwd = cwd
        self.hooks = hooks
    }

    func start(_ command: IntakeCommand) {
        if let given = command.token { commandToken = given }
        switch command.verb {
        case .ls(let project): list(project)
        case .show(let name, let view): show(name, view)
        case .create(let project, let intent, let allowNamedPaths): create(project, intent, allowNamedPaths: allowNamedPaths)
        case .wait(let name, let states, let attention, let timeout): wait(name, states, attention, timeout)
        case .release(let name): release(name)
        case .sendBack(let name, let note, let chosen): sendBack(name, note: note ?? "", chosen: chosen)
        case .reviewOp(let name, let task, let action): reviewOp(name, task: task, action: action)
        case .answer(let name, let answers, let recommended): answer(name, answers, recommended)
        case .choose(let name, let preset): choose(name, preset)
        case .note(let name, let change): note(name, change)
        case .start(let name, let preset, let file): startFidelity(name, preset, file)
        case .retry(let name): retry(name)
        case .tape(let name, let command): tape(name, command)
        case .rounds(let name, let edit): rounds(name, edit)
        case .defaultPlay(let name, let mode): defaultPlay(name, mode)
        case .threadList(let name): threadList(name)
        case .threadShow(let name, let thread): threadShow(name, thread)
        case .threadSend(let name, let thread, let text, let anchor): threadSend(name, thread, text, anchor)
        case .threadAnswer(let name, let thread, let answers, let recommended): threadAnswer(name, thread, answers, recommended)
        case .threadResolve(let name, let thread): threadResolve(name, thread)
        case .threadStop(let name, let thread): threadStop(name, thread)
        case .diffDecide(let name, let thread, let diff, let accept): diffDecide(name, thread, diff, accept: accept)
        case .reply(let name, let task, let fields, let note): reply(name, task, fields, note)
        }
    }

    /// `swarm pause P` / `swarm resume P`. Sent only for a project whose snapshot carries a
    /// swarm: an older Mac, which never sends one, would drop the socket on the unknown op.
    /// With `--intake`, only that intake's swarm, named by the id the snapshot's `swarms` carry;
    /// an intake with no live swarm there is refused here, without asking the Mac.
    func swarm(project token: String, intake name: String?, pause: Bool) {
        guard let project = project(token) else { return }
        guard let name else {
            guard project.swarm != nil else { return fail("\(project.name) has no swarm to \(pause ? "pause" : "resume").", code: "no_swarm") }
            return act(pause ? .swarmPause(project: project.id) : .swarmResume(project: project.id))
        }
        guard let id = intake(name) else { return }
        guard let swarm = project.liveSwarm(of: id)?.id else {
            return fail("\(summary(id)?.title ?? name) has no swarm.", code: "no_swarm")
        }
        act(pause ? .swarmPause(project: project.id, swarm: swarm) : .swarmResume(project: project.id, swarm: swarm))
    }

    /// `swarm ls [P]`: one row per swarm in the snapshot's `swarms`, which a Mac from before
    /// per-intake swarms does not send.
    func swarmList(project token: String?) {
        var projects = hooks.fleet().projects
        if let token {
            guard let project = project(token) else { return }
            projects = projects.filter { $0.id == project.id }
        }
        let rows = projects.flatMap { project in (project.swarms ?? []).map { (project, $0) } }
        if wantsJSON {
            hooks.out(CLIOutput.json(rows.map { SwarmStartOutput.Row(project: $0.0.id, swarm: $0.1) }))
        } else {
            hooks.out(SwarmStartOutput.list(rows))
        }
        finish(0)
    }

    // MARK: Reads

    private func list(_ token: String?) {
        var projects = hooks.fleet().projects
        if let token {
            guard let project = project(token) else { return }
            projects = projects.filter { $0.id == project.id }
        }
        hooks.out(wantsJSON ? CLIOutput.json(projects.map(IntakeOutput.ProjectRow.init)) : IntakeOutput.list(projects))
        finish(0)
    }

    private func show(_ name: String, _ view: IntakeCommand.View) {
        guard let id = intake(name) else { return }
        switch view {
        case .detail:
            detail(id) { detail in
                let project = CLIIntakeResolver.project(of: id, in: self.hooks.fleet())
                self.hooks.out(self.wantsJSON ? CLIOutput.json(detail) : IntakeOutput.detail(detail, project: project?.name))
                self.finish(0)
            }
        case .plan(let checkpoint, let changes):
            plan(id, checkpoint: checkpoint, changes: changes) { plan in
                self.hooks.out(self.wantsJSON ? CLIOutput.json(plan) : IntakeOutput.plan(plan))
                self.finish(0)
            }
        case .review:
            review(id) { review in
                self.hooks.out(self.wantsJSON ? CLIOutput.json(review) : IntakeOutput.review(review))
                self.finish(0)
            }
        }
    }

    // MARK: Create and wait

    private func create(_ projectName: String, _ intent: String, allowNamedPaths: Bool) {
        guard let project = project(projectName) else { return }
        // `intakes` is nil while Flight Control is off for the project, whatever the Mac can do.
        guard project.intakes != nil else { return fail(IntakeRefusal.sentence(code: "no_flight_control", message: nil, project: project.name), code: "no_flight_control") }
        guard project.canCreateIntake == true else {
            return fail("This Flight Deck is too old to start intakes from the command line. Update it.", code: "unsupported")
        }
        let id = UUID()
        let created = {
            self.hooks.out(self.wantsJSON ? CLIOutput.json(IntakeOutput.Created(id: id, project: project.id)) : id.uuidString)
            self.finish(0)
        }
        // Always sent without a grant first: what is granted is the list the Mac showed, not a blanket yes.
        func send(token: UUID, allowed: [String]?) {
            act(.intakeCreate(id: id, token: token, project: project.id, intent: intent, allowedNamedPaths: allowed), then: created, onRefusal: { code, message in
                guard [NamedPathsRefusal.code, NamedPathsRefusal.deniedCode, NamedPathsRefusal.uncheckedCode].contains(code) else { return false }
                let paths = NamedPathsRefusal.paths(inMessage: message ?? "")
                guard allowed == nil, allowNamedPaths, code == NamedPathsRefusal.code, let paths, !paths.isEmpty else {
                    // The Mac's own sentence: the paths, and what to do about them. Its machine-readable last line is not for people.
                    self.fail(NamedPathsRefusal.sentence(ofMessage: message ?? IntakeRefusal.sentence(code: code, message: nil)), code: code)
                    return true
                }
                self.hooks.err("flightdeck: Granting read-only access to: " + paths.joined(separator: ", "))
                // The refusal created nothing, so the same id is reused; the token is a fresh one.
                send(token: UUID(), allowed: paths)
                return true
            })
        }
        send(token: commandToken, allowed: nil)
    }

    /// Event-driven off the same stream `flightdeck wait` reads: every event and snapshot
    /// re-evaluates the intake's summary, including the ones an app restart replays.
    private func wait(_ name: String, _ states: [String], _ attention: Bool, _ timeout: TimeInterval?) {
        guard let id = intake(name) else { return }
        let evaluate = {
            guard !self.done else { return }
            guard let summary = self.summary(id) else {
                // A discarded intake leaves the list, so it can only be waited for by that state.
                if states.contains("discarded") { self.hooks.out("{}"); return self.finish(0) }
                return self.fail("That intake is gone from Flight Deck's list.", code: "gone")
            }
            if states.contains(summary.state) || (attention && summary.needsAttention) {
                self.hooks.out(CLIOutput.json(summary))
                self.finish(0)
            }
        }
        hooks.watch(evaluate)
        if let timeout {
            hooks.schedule(timeout) {
                guard !self.done else { return }
                self.hooks.err("flightdeck: timed out waiting for the intake \(IntakeOutput.waitingFor(states, attention))")
                self.finish(124)
            }
        }
        evaluate()
    }

    // MARK: Review and release

    private func release(_ name: String) {
        gated(name, \.review, "releasing from the command line") { id, _ in
            self.act(.intakeRelease(id: id, token: self.commandToken), onRefusal: { code, message in
                // The gate's own words, which the phone shows beside a disabled Release.
                guard code == "release_blocked" else { return false }
                self.review(id) { review in
                    let why = review.releaseHelp ?? review.exportRefusal
                    self.fail(IntakeRefusal.sentence(code: code, message: message) + (why.map { " \($0)" } ?? ""), code: code)
                }
                return true
            })
        }
    }

    private func sendBack(_ name: String, note: String, chosen: [String]) {
        gated(name, \.review, "sending tasks back from the command line") { id, _ in
            let send = { (nodes: [String]) in
                self.act(.intakeSendBack(id: id, token: self.commandToken, note: note, chosen: nodes))
            }
            guard !chosen.isEmpty else { return send([]) }
            self.review(id) { review in
                var nodes: [String] = []
                for token in chosen {
                    guard let task = self.task(token, in: review) else { return }
                    nodes.append(task.id)
                }
                send(nodes)
            }
        }
    }

    private func reviewOp(_ name: String, task token: String, action: String) {
        gated(name, \.review, "reviewing from the command line") { id, _ in
            self.review(id) { review in
                guard let task = self.task(token, in: review) else { return }
                // The row's op is the stable index a drop takes. A dropped row's own op is not
                // the one to undo: its `undoOp` is, the drop that took it (which may be another
                // task's). The phone sends the same.
                let op: Int
                switch action {
                case "drop":
                    guard !task.isDropped else { return self.fail("\(IntakeOutput.taskName(task)) is already dropped.", code: "unknown_op") }
                    op = task.op
                case "restore":
                    guard task.isDropped else { return self.fail("\(IntakeOutput.taskName(task)) is not dropped.", code: "unknown_op") }
                    op = task.undoOp ?? task.op
                default:
                    guard let drift = task.drift, drift.kind == "drifted" else {
                        return self.fail("\(IntakeOutput.taskName(task)) has no drift to confirm.", code: "unknown_op")
                    }
                    op = task.op
                }
                self.act(.intakeReviewOp(id: id, token: self.commandToken, op: op, action: action))
            }
        }
    }

    private func reply(_ name: String, _ taskToken: String, _ fields: [String], _ note: String) {
        gated(name, \.blockerReply, "answering a blocked task from the command line") { id, _ in
            self.review(id) { review in
                guard let task = self.task(taskToken, in: review) else { return }
                guard let blocker = task.blocker else {
                    return self.fail("\(IntakeOutput.taskName(task)) is not blocked.", code: "not_blocked")
                }
                switch BlockerAnswers.build(blocker, given: fields) {
                case .failure(let problem): self.usage(problem.message)
                case .success(let answers):
                    self.act(.intakeBlockerReply(id: id, token: self.commandToken, task: task.id, blockerKey: blocker.key,
                                                 answers: answers, note: note))
                }
            }
        }
    }

    // MARK: Planning

    private func answer(_ name: String, _ given: [String], _ recommended: Bool) {
        gated(name, \.structuredQuestions, "answering questions from the command line") { id, detail in
            guard let questions = detail.questions, let round = questions.round, let digest = questions.digest,
                  let open = questions.structured, !open.isEmpty
            else { return self.fail(IntakeRefusal.sentence(code: "stale_questions", message: nil), code: "stale_questions") }
            switch StructuredAnswers.build(open, given: given, recommended: recommended) {
            case .failure(let problem): self.usage(problem.message)
            case .success(let answers):
                self.act(.intakeAnswer(id: id, token: self.commandToken, round: round, digest: digest, answers: answers))
            }
        }
    }

    private func choose(_ name: String, _ preset: String) {
        gated(name, \.choose, "choosing a fidelity from the command line") { id, _ in
            self.act(.intakeChoose(id: id, token: self.commandToken, preset: preset))
        }
    }

    private func note(_ name: String, _ change: IntakeCommand.NoteChange) {
        switch change {
        case .add(let text, let kind, let checkpoint, let block, let quote):
            gated(name, \.steer, "steering from the command line") { id, _ in
                self.act(.intakeNote(id: id, token: self.commandToken, noteID: UUID(), kind: kind, text: text,
                                     checkpoint: checkpoint, block: block, quote: quote))
            }
        case .remove(let note):
            guard let noteID = UUID(uuidString: note) else { return usage("intake note: --remove needs the note's full id, got \"\(note)\"") }
            gated(name, \.steer, "steering from the command line") { id, _ in
                self.act(.intakeRemoveNote(id: id, token: self.commandToken, noteID: noteID))
            }
        case .retype(let note, let kind):
            guard let noteID = UUID(uuidString: note) else { return usage("intake note: --retype needs the note's full id, got \"\(note)\"") }
            gated(name, \.noteKind, "retyping a note from the command line") { id, _ in
                self.act(.intakeSetNoteKind(id: id, token: self.commandToken, noteID: noteID, kind: kind))
            }
        }
    }

    private func startFidelity(_ name: String, _ preset: String, _ file: String?) {
        gated(name, \.editRounds, "starting a fidelity with edited rounds") { id, detail in
            guard let stock = detail.choice?.presets?.first(where: { $0.preset == preset })?.config else {
                return self.fail(IntakeRefusal.sentence(code: "no_agents", message: nil), code: "no_agents")
            }
            guard let config = self.config(file) ?? (file == nil ? stock : nil) else { return }
            self.act(.intakeStart(id: id, token: self.commandToken, preset: preset, config: config, base: stock))
        }
    }

    private func rounds(_ name: String, _ edit: IntakeCommand.RoundsEdit) {
        gated(name, \.editRounds, "editing rounds from the command line") { id, detail in
            guard let base = detail.roundConfig else {
                return self.fail("This intake has no rounds to edit yet: choose a fidelity first.", code: "intake_moved_on")
            }
            var config = base
            if edit.configFile != nil {
                guard let loaded = self.config(edit.configFile) else { return }
                config = loaded
            }
            if let cap = edit.refinementCap { config.refinementCap = cap }
            if let cap = edit.polishCap { config.polishCap = cap }
            if let on = edit.freshEyes { config.freshEyesAndDedup = on }
            self.act(.intakeRounds(id: id, token: self.commandToken, config: config, base: base))
        }
    }

    private func retry(_ name: String) {
        gated(name, \.retry, "retrying from the command line") { id, _ in
            self.act(.intakeRetry(id: id, token: self.commandToken))
        }
    }

    private func tape(_ name: String, _ command: String) {
        gated(name, \.steer, "steering from the command line") { id, detail in
            var stage: String?
            if let controls = detail.board?.controls {
                // The Mac's own rule for what the tape allows now; naming it here is what lets
                // the refusal say which keys are live instead of a bare `not_allowed`.
                guard controls.enabled.contains(command) else {
                    let live = controls.enabled.isEmpty ? "none right now" : controls.enabled.map(IntakeArguments.kebab).joined(separator: ", ")
                    return self.fail("\(IntakeArguments.kebab(command)) isn't available on this intake right now (available: \(live)).", code: "not_allowed")
                }
                // ± act on the stage the tape names now, which the Mac checks against its own.
                stage = command == "extend" ? controls.extendStage : command == "trim" ? controls.trimStage : nil
            }
            self.act(.intakeTape(id: id, token: self.commandToken, command: command, stage: stage))
        }
    }

    private func defaultPlay(_ name: String, _ mode: String) {
        gated(name, \.steer, "steering from the command line") { id, _ in
            self.act(.intakeDefaultPlay(id: id, token: self.commandToken, mode: mode))
        }
    }

    // MARK: Threads and diffs

    private func threadList(_ name: String) {
        guard let id = intake(name) else { return }
        plan(id, checkpoint: nil) { plan in
            let threads = plan.threads ?? []
            self.hooks.out(self.wantsJSON ? CLIOutput.json(threads) : IntakeOutput.threads(threads))
            self.finish(0)
        }
    }

    private func threadShow(_ name: String, _ token: String) {
        guard let id = intake(name) else { return }
        thread(id, token) { summary in
            self.page(id, summary.id) { page in
                self.hooks.out(self.wantsJSON ? CLIOutput.json(page) : IntakeOutput.thread(page))
                self.finish(0)
            }
        }
    }

    private func threadSend(_ name: String, _ threadToken: String?, _ text: String, _ anchor: WireThreadAnchor?) {
        gated(name, \.threads, "ask threads from the command line") { id, _ in
            let send = { (thread: UUID?) in
                let sent = self.commandToken
                self.act(.intakeThreadSend(id: id, token: sent, threadID: thread, anchor: anchor, text: text), then: {
                    // A new thread is opened under the id of the token that opened it (the Mac's
                    // contract for `intake.thread.send`), so it can be named without a read.
                    if thread == nil { self.hooks.out(self.wantsJSON ? CLIOutput.json(IntakeOutput.Opened(thread: sent)) : sent.uuidString) }
                    self.finish(0)
                })
            }
            guard let threadToken else { return send(nil) }
            self.thread(id, threadToken) { send($0.id) }
        }
    }

    private func threadAnswer(_ name: String, _ threadToken: String, _ given: [String], _ recommended: Bool) {
        gated(name, \.threads, "ask threads from the command line") { id, _ in
            self.thread(id, threadToken) { summary in
                self.page(id, summary.id) { page in
                    // The newest turn's questions are the open ones; an answered turn has answers after it.
                    guard let turn = page.turns.max(by: { $0.seq < $1.seq }), let open = turn.questions, !open.isEmpty else {
                        return self.fail(IntakeRefusal.sentence(code: "stale_questions", message: nil), code: "stale_questions")
                    }
                    switch StructuredAnswers.build(open, given: given, recommended: recommended) {
                    case .failure(let problem): self.usage(problem.message)
                    case .success(let answers):
                        self.act(.intakeThreadAnswer(id: id, token: self.commandToken, threadID: summary.id, answers: answers, turn: turn.seq))
                    }
                }
            }
        }
    }

    private func threadResolve(_ name: String, _ threadToken: String) {
        gated(name, \.threads, "ask threads from the command line") { id, _ in
            self.thread(id, threadToken) { summary in
                self.act(.intakeThreadResolve(id: id, token: self.commandToken, threadID: summary.id))
            }
        }
    }

    private func threadStop(_ name: String, _ threadToken: String) {
        gated(name, \.threadStop, "stopping a thread's answer from the command line") { id, _ in
            self.thread(id, threadToken) { summary in
                self.act(.intakeThreadStop(id: id, token: self.commandToken, threadID: summary.id))
            }
        }
    }

    private func diffDecide(_ name: String, _ threadToken: String, _ diffToken: String?, accept: Bool) {
        gated(name, \.threads, "ask threads from the command line") { id, _ in
            self.thread(id, threadToken) { summary in
                self.page(id, summary.id) { page in
                    let diffs = page.diffs.filter { $0.state == "pending" || diffToken != nil }
                    let choices = diffs.map { CLIChoice(key: $0.id.uuidString, title: IntakeOutput.diffTitle($0)) }
                    let picked: CLIChoice
                    if let diffToken {
                        switch CLIPick.one(diffToken, among: choices) {
                        case .success(let found): picked = found
                        case .failure(let error): return self.pickFailed(error, kind: "diff")
                        }
                    } else if choices.count == 1 {
                        picked = choices[0]
                    } else {
                        return self.usage(choices.isEmpty ? "That thread has no diff waiting on you."
                                          : (["That thread has \(choices.count) diffs waiting; name one:"] + choices.map { "  \($0.key)  \($0.title)" }).joined(separator: "\n"))
                    }
                    guard let diffID = UUID(uuidString: picked.key) else { return }
                    self.act(.intakeDiffDecide(id: id, token: self.commandToken, threadID: summary.id, diffID: diffID, accept: accept))
                }
            }
        }
    }

    // MARK: Plumbing

    /// A fresh read of the intake's detail, and then `then` only when the Mac has said it takes
    /// this kind of command: an older one drops the socket on an op it does not know, which
    /// would read as a disconnect rather than a reason.
    private func gated(_ name: String, _ flag: KeyPath<WireIntakeDetail, Bool?>, _ what: String,
                       then: @escaping (UUID, WireIntakeDetail) -> Void) {
        guard let id = intake(name) else { return }
        detail(id) { detail in
            guard detail[keyPath: flag] == true else {
                return self.fail("This Flight Deck is too old for \(what). Update it.", code: "unsupported")
            }
            then(id, detail)
        }
    }

    private func detail(_ id: UUID, then: @escaping (WireIntakeDetail) -> Void) {
        read(.intakeDetail(id: id, ifNot: nil)) { frame in
            guard case .intakeDetail(_, let detail?) = frame else { return self.unexpected() }
            then(detail)
        }
    }

    private func review(_ id: UUID, then: @escaping (WireReleaseReview) -> Void) {
        read(.intakeReview(id: id)) { frame in
            guard case .intakeReview(_, let review) = frame else { return self.unexpected() }
            then(review)
        }
    }

    private func plan(_ id: UUID, checkpoint: Int?, changes: Bool = false, then: @escaping (WireIntakePlan) -> Void) {
        read(.intakePlan(id: id, checkpoint: checkpoint, changes: changes)) { frame in
            guard case .intakePlan(_, let plan) = frame else { return self.unexpected() }
            then(plan)
        }
    }

    private func page(_ id: UUID, _ thread: UUID, then: @escaping (WireThreadPage) -> Void) {
        read(.intakeThreadGet(id: id, threadID: thread, since: nil)) { frame in
            guard case .intakeThread(_, let page) = frame else { return self.unexpected() }
            then(page)
        }
    }

    /// A thread named as typed, among the ones the intake's plan lists.
    private func thread(_ id: UUID, _ token: String, then: @escaping (WireThreadSummary) -> Void) {
        plan(id, checkpoint: nil) { plan in
            let threads = plan.threads ?? []
            let choices = threads.map { CLIChoice(key: $0.id.uuidString, title: $0.title) }
            switch CLIPick.one(token, among: choices) {
            case .success(let found): then(threads.first { $0.id.uuidString == found.key }!)
            case .failure(let error): self.pickFailed(error, kind: "thread")
            }
        }
    }

    private func task(_ token: String, in review: WireReleaseReview) -> WireReviewTask? {
        let choices = review.tasks.map { CLIChoice(key: $0.id, names: [$0.shownID].compactMap { $0 }, title: $0.title) }
        switch CLIPick.one(token, among: choices) {
        case .success(let found): return review.tasks.first { $0.id == found.key }
        case .failure(let error): pickFailed(error, kind: "task"); return nil
        }
    }

    /// A reply to a read: `then` on the frame it asked for, a refusal on an `err`.
    private func read(_ request: FleetRequest, then: @escaping (ServerFrame) -> Void) {
        let cid = hooks.request(request)
        hooks.expect(cid) { frame in
            guard !self.done else { return }
            if case .err(_, let code, let message) = frame { return self.refused(code, message) }
            then(frame)
        }
    }

    /// Sends a command and finishes on its `ack`, or runs `then` instead. `onRefusal` may take
    /// an `err` over (it returns true) to say more than the code does.
    private func act(_ command: FleetCommand, then: (() -> Void)? = nil, onRefusal: ((String, String?) -> Bool)? = nil) {
        let cid = hooks.send(command)
        hooks.expect(cid) { frame in
            guard !self.done else { return }
            switch frame {
            case .ack: if let then { then() } else { self.finish(0) }
            case .err(_, let code, let message):
                if onRefusal?(code, message) != true { self.refused(code, message) }
            default: self.unexpected()
            }
        }
    }

    private func intake(_ name: String) -> UUID? {
        let fleet = hooks.fleet()
        switch CLIIntakeResolver.intake(name, in: fleet) {
        case .success(let id): return id
        case .failure(.notFound(let token)):
            let anyOn = fleet.projects.contains { $0.intakes != nil }
            usage("no intake matches \"\(token)\"" + (anyOn ? "" : " (Flight Control is off in every project)"))
        case .failure(.ambiguous(let token, let ids)):
            let titles = Dictionary(fleet.projects.flatMap { $0.intakes ?? [] }.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            usage((["\"\(token)\" matches \(ids.count) intakes:"] + ids.map { "  \($0.uuidString)  \(titles[$0] ?? "")" }).joined(separator: "\n"))
        case .failure(.noSelf):
            usage("an intake is not a tab; name it by id or title")
        }
        return nil
    }

    private func project(_ token: String) -> WireProject? {
        let fleet = hooks.fleet()
        switch CLISessionResolver.project(token, in: fleet, cwd: cwd) {
        case .success(let id): return fleet.projects.first { $0.id == id }
        case .failure(.ambiguous(let token, let ids)):
            let names = Dictionary(fleet.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            usage((["\"\(token)\" matches \(ids.count) projects:"] + ids.map { "  \($0.uuidString)  \(names[$0] ?? "")" }).joined(separator: "\n"))
        case .failure(let error):
            if case .notFound(let token) = error { usage("no project matches \"\(token)\"") } else { usage("a project is not a tab") }
        }
        return nil
    }

    private func summary(_ id: UUID) -> WireIntakeSummary? {
        hooks.fleet().projects.lazy.flatMap { $0.intakes ?? [] }.first { $0.id == id }
    }

    private func config(_ file: String?) -> WireRoundConfig? {
        guard let file else { return nil }
        guard let data = hooks.readFile(file) else { usage("cannot read \(file)"); return nil }
        guard let config = try? JSONDecoder().decode(WireRoundConfig.self, from: data) else {
            usage("\(file) is not a rounds config (the JSON `flightdeck intake show ID --json` prints as roundConfig)")
            return nil
        }
        return config
    }

    private func pickFailed(_ error: CLIPickError, kind: String) {
        switch error {
        case .notFound(let token): usage("no \(kind) matches \"\(token)\"")
        case .ambiguous(let token, let choices):
            usage((["\"\(token)\" matches \(choices.count) \(kind)s:"] + choices.map { "  \($0.key)  \($0.title)" }).joined(separator: "\n"))
        }
    }

    private func unexpected() { fail("Flight Deck sent a reply this command does not understand.", code: "unexpected_reply") }

    private func refused(_ code: String, _ message: String?) {
        fail(IntakeRefusal.sentence(code: code, message: message), code: code)
    }

    /// Exit 1: the Mac (or what it reported) said no. One plain sentence on stderr; under
    /// `--json` the code rides on stdout too, for a script that matches on it.
    private func fail(_ sentence: String, code: String) {
        guard !done else { return }
        hooks.err("flightdeck: \(sentence)")
        if askedJSON { hooks.out(CLIOutput.json(IntakeOutput.Failure(code: code, error: sentence))) }
        finish(1)
    }

    /// Exit 2: the command line, not Flight Deck, is what is wrong.
    private func usage(_ message: String) {
        guard !done else { return }
        hooks.err("flightdeck: \(message)")
        finish(2)
    }

    private func finish(_ status: Int32) {
        guard !done else { return }
        done = true
        hooks.finish(status)
    }
}
