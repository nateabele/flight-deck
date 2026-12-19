import FleetKit
import Foundation
import IntakeKit

/// What a landing asks, and what comes back: the Integrator's answers, fixes, a person's Retry, and the task
/// for a main that fails its own tests.
extension ProjectLandings {
    // MARK: Asking the Integrator

    /// Always false: the answer comes as a request. Aside, because it can take minutes to put the question.
    func ask(_ run: LandingRun) -> Bool {
        guard let question = run.question, asked[run.id] != question else { return false }
        asked[run.id] = question
        let notes = book[notes: run.id]
        let ask: LandingAsk = run.stage == .conflict ? .conflict(run.conflicts)
            : .failed(logs: run.gates.map(gates.log), main: book.mainTests.last { $0.commit == run.mainTip }.map { gates.log($0.run) },
                      failures: run.failures, undecided: notes.isUndecided)
        aside { [weak self, service] in
            let has = await service.helper?.ask(ask, run: run) ?? false
            // False also when the landing went on without it, and then there is nothing to stop.
            guard let self, !has, let now = self.run(run.id), now.question == question else { return }
            fail(now, service.helper?.refusal(project: project) ?? "the Integrator could not be asked")
            kick()
        }
        return false
    }

    /// The Integrator will not answer.
    func noAnswer(_ stopped: LandingAgent.Stopped) {
        guard let run = run(stopped.run), run.question != nil else { return }
        fail(run, stopped.reason)
    }

    // MARK: Its answers

    /// The run with the open question; `intake` narrows it.
    func open(_ intake: UUID?) -> LandingRun? { book.runs.first { $0.question != nil && (intake == nil || $0.intake == intake) } }

    func answer(_ request: WireLandingRequest, fromPerson: Bool) async -> WireLandingReply {
        // One at a time, so that a command that is run twice counts once.
        ownersNow = nil
        let reply = await alone { await self.take(request, fromPerson) }
        // A person's answer in its place ends its question too, but it does not know that (`LandingAgent.pass`).
        if !fromPerson, reply.status == "ok" { service.helper?.answered(project: project) }
        kick()
        return reply
    }

    private func take(_ request: WireLandingRequest, _ fromPerson: Bool) async -> WireLandingReply {
        typealias Op = WireLandingRequest.Op
        let intake = fromPerson ? request.intake.flatMap(UUID.init(uuidString:)) : nil
        guard request.intake == nil || !fromPerson || intake != nil else { return LandingService.refused(LandingText.noSuchIntake) }
        guard let run = open(intake), let question = run.question else { return LandingService.refused(LandingText.questionIsOver) }
        guard run.accepts(about: request.about, fromPerson: fromPerson) else { return LandingService.refused(LandingText.otherQuestion(question)) }
        guard (run.stage == .conflict) == (request.op == Op.resolved) else { return LandingService.refused(LandingText.wrongAnswer(run.stage)) }
        if run.stage == .conflict { return await conclude(run) }
        guard let merge = run.merge else { return LandingService.refused(LandingText.questionIsOver) }
        let text = request.text ?? ""
        switch request.op {
        case Op.blame: return await blame(run, merge, request.tasks ?? [], text)
        case Op.file: return await file(run, merge, request.title ?? "", text)
        default:
            log(.lane, "the failed tests are not the branch's: " + LandingText.plain(text), run)
            apply(.notOurs(of: merge), to: run.id)
            return ok(LandingText.goesOn)
        }
    }

    private func ok(_ text: String) -> WireLandingReply { WireLandingReply(status: "ok", text: text) }

    func conclude(_ run: LandingRun) async -> WireLandingReply {
        guard let source = run.source, let main = run.mainTip else { return LandingService.refused(LandingText.questionIsOver) }
        let merge = await git.conclude(main: main, lane: source, message: LandingText.message(run), in: landing)
        guard current(run) != nil else { return LandingService.refused(LandingText.questionIsOver) }
        switch merge {
        case .built(let commit):
            apply(.resolved(commit, from: source, main: main), to: run.id)
            return ok(LandingText.merged)
        case .conflicts(let files): return LandingService.refused(LandingText.unresolved(files))
        case .failed(let why): return LandingService.refused(LandingText.notMerged(LandingText.plain(why, places: places(run))))
        case .nothingToLand: return LandingService.refused(LandingText.questionIsOver)
        }
    }

    private func blame(_ run: LandingRun, _ merge: String, _ named: [String], _ reason: String) async -> WireLandingReply {
        let tasks = named.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let strangers = tasks.filter { owners[$0] != run.intake }
        guard !tasks.isEmpty, strangers.isEmpty else { return LandingService.refused(LandingText.notTheBranchs(strangers.isEmpty ? ["Nothing"] : strangers)) }
        let comment = LandingText.failure(reason: publicText(reason, run), tail: tail(run.gates.last, run), intake: run.intake)
        var open: [String] = []
        for task in tasks where await swarms?.backend.reopen(task, comment: comment, project: url) == true { open.append(task) }
        guard !open.isEmpty else { return LandingService.refused(LandingText.notReopened(tasks)) }
        let failed = tasks.filter { !open.contains($0) }
        if !failed.isEmpty { log(.error, "\(LandingText.list(failed)) could not be reopened for its failed tests", run) }
        return assigned(open, run, merge, LandingText.reopened(open, failed: failed))
    }

    private func file(_ run: LandingRun, _ merge: String, _ title: String, _ body: String) async -> WireLandingReply {
        let body = LandingText.failure(reason: publicText(body, run), tail: tail(run.gates.last, run), intake: run.intake)
        // A leading dash would read as an option of br.
        let title = String(publicText(title, run).drop { $0 == "-" || $0 == " " })
        guard let block = await newestBlock(run.intake, swarm: run.swarm),
              let task = await swarms?.backend.createTask(title: title.isEmpty ? "Fix the tests of this branch" : title, description: body, block: block,
                                                          intake: run.intake, key: "landing-" + merge.prefix(12), project: url) else {
            return LandingService.refused(LandingText.notFiled)
        }
        return assigned([task], run, merge, LandingText.filed(task))
    }

    private func assigned(_ tasks: [String], _ run: LandingRun, _ merge: String, _ text: String) -> WireLandingReply {
        guard current(run) != nil else { return LandingService.refused(LandingText.questionIsOver) }
        for task in tasks { justClosed[task] = nil }
        apply(.fixAssigned(tasks, of: merge), to: run.id)
        if let why = nobodyFixes(tasks, run) {
            fail(run, why)
            return ok(text + " " + why + ".")
        }
        return ok(text)
    }

    /// Why no agent will ever take these fixes, or nil. An intake that is archived or in the Trash gets no agents
    /// for a task that is opened now, and the landing would wait for ever.
    private func nobodyFixes(_ tasks: [String], _ run: LandingRun) -> String? {
        // Archiving changes nothing for a swarm that runs: it goes on with the tasks that it had, and takes one of
        // them again when it is open.
        let live = swarms?.liveRecords(forProject: project) ?? []
        let tasks = tasks.filter { task in !live.contains { ($0.filter.intakeTasks ?? []).contains(task) || $0.agents.contains { $0.task == task } } }
        guard !tasks.isEmpty else { return nil }
        return switch inputs.reach(run.intake) {
        case .planned: nil
        case .archived: LandingText.archived(run.title, tasks)
        case .trashed: LandingText.inTrash(run.title, tasks)
        }
    }

    // MARK: Fixes

    /// The graph can be older than the reopening, so only br's own word ends a fix.
    func lookAtFixes(_ run: LandingRun) async {
        // Those that are closed need nobody.
        if inputs.reach(run.intake) != .planned, let open = await openFixes(run), !open.isEmpty, current(run)?.fixes == run.fixes,
           let why = nobodyFixes(open, run) { return fail(run, why) }
        if let graph = inputs.graph(project),
           run.fixes.contains(where: { graph.beads[$0].map { !IntakeDisplayStatus.isClosed($0.status) } ?? false }) { return waits(run, for: nil) }
        guard let open = await openFixes(run) else { return waits(run, for: .retrying("its tasks cannot be read")) }
        guard current(run)?.fixes == run.fixes else { return }
        waits(run, for: nil)
        if open.isEmpty { apply(.fixesClosed, to: run.id) }
    }

    /// Nil when one could not be read.
    func openFixes(_ run: LandingRun) async -> [String]? {
        var open: [String] = []
        for task in run.fixes {
            guard let reading = await swarms?.backend.status(task, project: url) else { return nil }
            if !["closed", "tombstone"].contains(reading.status) { open.append(task) }
        }
        return open
    }

    // MARK: A person's Retry

    /// Nil when the landing goes on; else why it does not, or what it waits for.
    func retry(_ record: SwarmRecord) async -> String? {
        guard service.isOn(project), let swarms else { return LandingText.off }
        ownersNow = nil
        defer { kick() }
        // No full stop: its end can be a command.
        if let why = halfwayText { return LandingText.stands(stopped: why) }
        if book.moving != nil { return LandingText.gitStillWrites.prefix(1).uppercased() + LandingText.gitStillWrites.dropFirst() + "." }
        if let run = run(for: record) {
            switch run.stage {
            case .fixing: apply(.retry(open: run.fixes), to: run.id)
            case .halted:
                // One that cannot be read any more must not stop the person: it counts as closed.
                let open = await openFixes(run) ?? []
                guard current(run) != nil else { return nil }
                if !open.isEmpty, let why = nobodyFixes(open, run) { return LandingText.stands(stopped: why) + "." }
                if record.state == .stopped {
                    guard let others = otherOpenTasks(record, than: open) else { return LandingText.noTasksYet }
                    guard others.isEmpty else { return LandingText.openTasks }
                    guard let again = swarms.startAgain(record.id) else { return LandingText.unread }
                    if let i = book.runs.firstIndex(where: { $0.id == run.id }) { book.runs[i].swarm = again.id }
                }
                apply(.retry(open: open), to: run.id)
            default: return LandingText.busy(wire(run).line, needsYou: run.needsYou)
            }
            return nil
        }
        if record.state == .stopped {
            guard let open = openTasks(record) else { return LandingText.noTasksYet }
            guard open.isEmpty else { return LandingText.openTasks }
        }
        let standing = await standing(record)
        guard let now = swarms.record(id: record.id), run(for: now) == nil else { return nil }
        switch standing {
        case nil: return LandingText.unread
        case .landed(let main)?:
            await accept(now, in: [main])
            return LandingText.allOnMain
        case .gone?: return LandingText.gone(now.laneRef?.branch ?? "") + "."
        case .noMain(let why)?: return LandingText.plain(why) + "."
        case .ahead(let tip, let main)?: await accept(now, in: [tip, main])
        }
        var live = now
        if now.state == .stopped {
            guard let again = swarms.startAgain(now.id) else { return LandingText.unread }
            live = again
        }
        _ = begin(live, Set((live.intake.flatMap(unlanded) ?? [:]).keys), after: nil)
        return nil
    }

    /// The card says that the work of some closed tasks is not there, and the person says that nothing is missing.
    private func accept(_ record: SwarmRecord, in tips: [String]) async {
        guard let intake = record.intake, let found = await look(for: unlanded(intake) ?? [:], of: intake, in: tips) else { return }
        let tasks = found.missing + found.unread
        guard !tasks.isEmpty else { return }
        book.accepted[intake.uuidString, default: []].formUnion(tasks)
        commit()
    }

    /// Those of its intake that are still open. With them, starting the swarm again would do more than land.
    private func otherOpenTasks(_ record: SwarmRecord, than known: [String]) -> [String]? { openTasks(record)?.filter { !known.contains($0) } }

    /// Nil while they are not known, which is not "none".
    func openTasks(_ record: SwarmRecord) -> [String]? {
        guard let intake = record.intake, let graph = graph() else { return nil }
        let owners = owners
        return graph.beads.values.filter {
            !IntakeDisplayStatus.isClosed($0.status) && owners[$0.id] == intake && !TaskGate.isGate($0)
        }.map(\.id)
    }

    // MARK: Main fails its own tests

    /// One report at a time: while its task is open, later commits of main have the same trouble.
    func noteRedMain(_ commit: String, _ failures: [String], _ run: LandingRun) {
        if let known = book.redMain {
            guard known.commit != commit else { return }
            if let task = known.task {
                guard let status = inputs.graph(project)?.beads[task]?.status, IntakeDisplayStatus.isClosed(status) else { return }
            } else if known.tries < Self.mostTries { return }
        }
        book.redMain = .init(commit: commit, failures: failures, run: book.mainTests.last { $0.commit == commit }?.run, task: nil, intake: run.intake)
    }

    /// How often the task for a red main is tried. Then the person hears of it instead.
    private static let mostTries = 3

    /// In the intake that works on main, or as a need where there is none. The landing does not wait for it.
    func fileRedMain() async {
        guard let red = book.redMain, red.task == nil, red.tries < Self.mostTries, let swarms else { return }
        let owner = swarms.liveRecords(forProject: project).first { $0.lane == .main && $0.intake != nil }
        let intake = owner?.intake ?? red.intake
        let text = LandingText.redMain(commit: red.commit, failures: red.failures.map { forTask($0, places: [landing, project]) }, tail: red.run.map { publicTail($0, places: [landing, project]) } ?? "", intake: intake)
        var task: String?
        let key = "landing-main-" + red.commit.prefix(12)
        var isNeed = false
        if let owner, let block = await newestBlock(intake, swarm: owner.id) {
            task = await swarms.backend.createTask(title: text.title, description: text.body, block: block, intake: intake,
                                                   key: key, project: url)
        } else {
            isNeed = true
            let need = Need(kind: .signoff, source: .inferred, evidence: "Main fails its own tests at \(red.commit.prefix(12)).")
            task = await swarms.backend.createNeed(title: text.title, description: text.body, need: need, key: key, project: url)
        }
        // A need waits for the person. A task has its agent.
        if isNeed ? task != nil || red.tries + 1 == Self.mostTries : task == nil && red.tries + 1 == Self.mostTries {
            let name = owner.map { $0.intake.flatMap { swarms.intakeTitle($0) } ?? "the intake on main" }
            inputs.alert(red.run ?? red.intake, project, text.title, LandingText.redMainUnfiled(red.failures.map { LandingText.plain($0) }, intake: name, hasNeed: task != nil))
        }
        guard book.redMain?.commit == red.commit else { return }
        book.redMain?.task = task
        book.redMain?.tries += 1
        book.redMain?.intake = intake
        // Over an older one too: the new task's agent asks for this log. A branch keeps the log of its own tests.
        if let run = red.run, owner != nil { book.logs[intake.uuidString] = run }
        commit()
    }

    // MARK: Parts

    /// How the newest closed task of an intake was run. A new one like it then finds an agent.
    private func newestBlock(_ intake: UUID, swarm: UUID) async -> ExecutionBlock? {
        let owners = owners
        let closed = inputs.graph(project)?.beads.values.filter { $0.status == "closed" && owners[$0.id] == intake }
            .sorted { ($0.updatedAt ?? "", $0.id) > ($1.updatedAt ?? "", $1.id) } ?? []
        var block: ExecutionBlock?
        for task in closed.prefix(3) where block == nil { block = await swarms?.backend.block(of: task.id, project: url) }
        block = block ?? swarms?.record(id: swarm)?.agents.max { $0.stateSince < $1.stateSince }?.block.block
        // Its pin was a person's choice for that one task.
        block?.pinned = false
        return block
    }

    private func tail(_ test: UUID?, _ run: LandingRun) -> String { test.map { publicTail($0, places: [landing, run.worktree, project]) } ?? "" }

    private func publicTail(_ test: UUID, places: [String]) -> String { forTask(gates.tail(test, lines: 60), places: places) }

    private func publicText(_ text: String, _ run: LandingRun) -> String { forTask(text, places: [landing, run.worktree, project]) }

    /// The one way for any text into a task, which the project may publish: no place of this Mac, and no secret
    /// that a test printed. Secrets first as well: one with a "/" in it would otherwise lose only a part.
    private func forTask(_ text: String, places: [String]) -> String {
        let places = places + places.compactMap(CheckoutPath.real)
        func clean(_ text: String) -> String { SecretRedaction.redact(LandingText.withoutPlaces(SecretRedaction.redact(text), places: places)) }
        // A color's code ends in a letter, which would stand right before a token or a path and hide its start. With
        // a mark in its place first, and then without, since a code can also stand inside one.
        let mark = "\u{E000}", short = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(Self.short).joined(separator: "\n")
        return clean(clean(LandingText.withoutCodes(short, mark: mark)).replacingOccurrences(of: mark, with: ""))
    }
    /// Characters of a line that are read for a task, which shows far fewer. One line can be a megabyte.
    private static let longestLine = 4_000

    /// Cut between two words: half a token would look like none.
    private static func short(_ line: Substring) -> String {
        guard line.utf8.count > longestLine else { return String(line) }
        let start = line.prefix(longestLine)
        return (start.lastIndex(where: \.isWhitespace).map { String(start[..<$0]) } ?? "") + "…"
    }
}
