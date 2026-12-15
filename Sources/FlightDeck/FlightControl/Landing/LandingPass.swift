import FleetKit
import Foundation
import IntakeKit

/// One pass: which landings begin, which one has the turn, and the merge.
extension ProjectLandings {
    /// Steps in one pass. Each is a merge, a judged test or an update of main, so only a main that moves all
    /// the time gets there, and then the next pass goes on.
    private static let mostSteps = 30

    func step() async {
        guard swarms != nil else { return }
        if isFirst { await afterLaunch(); isFirst = false }
        // First: Turn Off stops the swarms too, and that must not read as a person's stop.
        guard service.isOn(project) else { return turnOff() }
        follow()
        await goOn()
        await startDue()
        for run in oldestFirst where run.stage == .fixing { await lookAtFixes(run) }
        for run in oldestFirst where run.stage == .draining { await drain(run) }
        for run in oldestFirst where run.stage == .waitingForMain && run.needsYou { _ = await land(run) }
        for _ in 0..<Self.mostSteps {
            guard service.isOn(project), let run = nextTurn(), await advance(run) else { break }
            commit()
            // The lane that just landed is held until main is in it. It must not wait for the next merge.
            if !updating.isEmpty { await updateLanes() }
        }
        await updateLanes()
        await fileRedMain()
        await lookAtResting()
        _ = isFolderFree()
        outside()
        alarms()
        commit()
        retireIntegrator()
    }

    /// Flight Control is off: nothing may go on, and the branches stay. A landing that had stopped still says why.
    private func turnOff() {
        for run in book.runs where run.stage != .halted { drop(run) }
        updating = []
        resting = [:]
        _ = isFolderFree()
        outside()
        commit()
        service.helper?.retire(project: project)
    }

    private func retireIntegrator() {
        guard book.runs.isEmpty, swarms?.liveRecords(forProject: project).contains(where: { $0.laneRef != nil }) == false else { return }
        service.helper?.retire(project: project)
    }

    /// What the saved stage alone does not say.
    private func afterLaunch() async {
        // Started, and the app quit before it noted that. It would share the folder with the next one.
        for test in gates.unfinished(in: landing) where !book.keptRuns.contains(test) {
            book.tests.insert(test)
            gates.cancel(test)
        }
        // The merge was concluded, and the app quit before it noted that. The Integrator thinks it is done.
        for run in book.runs where run.stage == .conflict {
            guard let source = run.source, let main = run.mainTip, let open = await git.merged(in: landing), open.parents == [main, source] else { continue }
            _ = await conclude(run)
        }
    }

    /// The swarms' side may have changed: a branch is found by its name, whichever swarm has it now.
    private func follow() {
        for run in book.runs {
            guard let record = swarms?.records(forProject: project).last(where: { $0.laneRef?.branch == run.branch }), record.isLaneMade else {
                // Its lane was removed, which happens only once main has all of it.
                drop(run)
                continue
            }
            if run.swarm != record.id, let i = book.runs.firstIndex(where: { $0.id == run.id }) { book.runs[i].swarm = record.id }
            // The person did that, so no notification.
            if record.state == .stopped, run.stage != .halted { fail(run, LandingText.stopped, until: .swarm, quietly: true) }
        }
    }

    /// Landings that stopped over something that is over.
    private func goOn() async {
        for run in book.runs where run.stage == .halted {
            let isOver: Bool
            switch book[notes: run.id].goesOnWith {
            case .settings?: if case .ready = inputs.settings(project) { isOver = true } else { isOver = false }
            case .swarm?: isOver = swarms?.record(id: run.swarm).map { $0.state == .running || $0.state == .idle } ?? false
            case nil: isOver = false
            }
            guard isOver, let open = await openFixes(run), current(run) != nil else { continue }
            apply(.retry(open: open), to: run.id)
        }
    }

    // MARK: Beginning

    struct Progress: Equatable { var closed: Set<Int>, canWork: Bool }

    /// Nil while it is not known.
    private func progress(_ record: SwarmRecord) -> Progress? {
        guard let swarms, let intake = record.intake, let graph = graph(), let closed = inputs.closedWaves(intake, Set(justClosed.keys)) else { return nil }
        let hidden = swarms.code[project]?.hidden[record.id] ?? [:]
        let canWork = !isQuiet(record) || (record.filter.intakeTasks ?? []).contains { task in
            graph.beads[task]?.status == "in_progress"
                || (ReconcilePlanner.isReady(task, in: graph, hidden: hidden) && !record.held.contains(task))
        }
        return Progress(closed: closed, canWork: canWork)
    }

    private func startDue() async {
        for record in swarms?.liveRecords(forProject: project) ?? [] { await beginIfDue(record) }
    }

    /// Also called between two passes, and beside one: `begin` looks again.
    func beginIfDue(_ record: SwarmRecord) async {
        let halted = run(for: record)
        guard record.hasWorktree, record.state == .running || record.state == .idle, let intake = record.intake,
              halted == nil || halted?.stage == .halted, let progress = progress(record) else { return }
        let open = progress.closed.subtracting(book.landed(intake))
        // Asked before git is: most passes end here.
        guard !open.isEmpty || !progress.canWork else { return }
        func isDue(_ tip: String) -> Bool {
            LandingPolicy.due(ahead: true, closedWaves: progress.closed, landedWaves: book.landed(intake), canWork: progress.canWork, tip: tip, halted: halted)
        }
        switch await standing(record) {
        case nil: return
        case .noMain(let why)?:
            guard isDue("") else { return }
            var isReady = false
            if case .ready = inputs.settings(project) { isReady = true }
            begin(record, open, after: halted).map { fail($0, why, until: isReady ? nil : .settings) }
        case .landed?:
            // Somebody merged it by hand, or the wave changed no file.
            if let halted, run(halted.id)?.stage == .halted { drop(halted) }
            if !open.isEmpty { book.landed[intake.uuidString, default: []].formUnion(open) }
        case .ahead(let tip)?:
            if isDue(tip) { _ = begin(record, open, after: halted) }
        }
    }

    /// A lane whose tasks are all closed while main lacks its work, and no landing is open: the person sees
    /// "Landing" there, and has to see for what. Found in the pass, because the screens ask at each redraw.
    private func lookAtResting() async {
        var found: [String: WireLanding] = [:]
        for record in swarms?.records(forProject: project) ?? [] where record.keepsLane && run(for: record) == nil {
            guard let lane = record.laneRef, inputs.graph(project) != nil, openTasks(record).isEmpty else { continue }
            let standing = await standing(record)
            // It moved on while git was asked.
            guard run(for: record) == nil, let now = swarms?.record(id: record.id), now.keepsLane else { continue }
            // With nothing new on its branch it is done, unless it stopped itself: the work can be on another
            // branch of its folder.
            let stoppedItself = now.state == .paused && now.banner != nil
            guard standing != .landed || stoppedItself else { continue }
            let line: String
            var needsYou = true
            switch now.state {
            case .stopped: line = LandingText.waitsForRetry
            case .paused:
                // The pause that every start of the app begins with ends by itself.
                if now.banner == SwarmStore.restartBanner { continue }
                line = now.banner.map(LandingText.waitsForYou) ?? LandingText.waitsForResume
            case .running, .idle, .draining:
                guard standing == nil else { continue }
                line = LandingText.gitIsSilent
                needsYou = false
            }
            let since = resting[lane.branch].flatMap { $0.line == line ? $0.since : nil } ?? self.now
            let isLong = self.now.timeIntervalSince(since) >= LandingWait.long
            found[lane.branch] = WireLanding(stage: LandingStage.queued.rawValue, line: line, since: since, needsYou: needsYou || isLong)
        }
        resting = found
    }

    enum Standing: Equatable { case ahead(tip: String), landed, noMain(String) }

    /// How a lane's branch stands to main. Nil when git could not say.
    func standing(_ record: SwarmRecord) async -> Standing? {
        guard let lane = record.laneRef, let keeper = swarms?.laneKeeper else { return nil }
        switch await keeper.mainBranch(of: project) {
        case .unknown:
            if case .invalid(let why) = inputs.settings(project) { return .noMain(LandingText.invalidSettings(why)) }
            return nil
        case .missing(let why): return .noMain(why)
        case .branch(let main):
            guard let branches = await git.branches(in: project), let mainTip = branches.tips[main] else { return nil }
            guard let tip = branches.tips[lane.branch] else { return .landed }
            let pair = tip + " " + mainTip
            if aheadOf[pair] == nil {
                guard let isOnMain = await git.contains(tip, in: mainTip, checkout: project) else { return nil }
                if aheadOf.count > 50 { aheadOf = [:] }
                aheadOf[pair] = !isOnMain
            }
            return aheadOf[pair] == true ? .ahead(tip: tip) : .landed
        }
    }

    /// Nil when another landing of the branch began while git was asked.
    func begin(_ record: SwarmRecord, _ waves: Set<Int>, after halted: LandingRun?) -> LandingRun? {
        guard let lane = record.laneRef, let intake = record.intake, let swarms, service.isOn(project) else { return nil }
        let known = run(for: record)
        guard known == nil || known?.stage == .halted else { return nil }
        if let known { drop(known) }
        let title = swarms.intakeTitle(intake).map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") } ?? lane.branch
        var run = LandingRun(project: project, intake: intake, swarm: record.id, title: title, branch: lane.branch, worktree: lane.worktree,
                             waves: waves, since: now, startedAt: now)
        // A branch that never gets green would otherwise go round for ever, with a new landing each time.
        run.fixRounds = halted?.fixRounds ?? 0
        book.runs.append(run)
        log(.lane, LandingText.hold(run).prefix(1).uppercased() + LandingText.hold(run).dropFirst(), run)
        outside()
        commit()
        return run
    }

    // MARK: Waiting for the lane

    /// No agent of the swarm has a task, and none is being started.
    func isQuiet(_ record: SwarmRecord) -> Bool { swarms?.controller(id: record.id)?.isQuiet ?? false }

    private func drain(_ run: LandingRun) async {
        guard let swarms, !swarms.awaitingFirstPass, let record = swarms.record(id: run.swarm), let lane = record.laneRef else { return }
        guard isQuiet(record) else {
            let names = record.agents.filter { $0.state == .working || $0.state == .starting }.map(\.agentName)
            return waits(run, for: names.isEmpty ? nil : .agents(names))
        }
        // It may still commit: one that goes on after it closed its task, or a person who types there.
        guard !swarms.isAtWork(record) else {
            let names = record.agents.filter { swarms.host?.isAgentWorking($0.session) == true }.map(\.agentName)
            return waits(run, for: .tabs(names.isEmpty ? ["a tab of its branch"] : names))
        }
        let isThere = swarms.laneKeeper?.hasWorktree(lane.worktree) == true
        let place = isThere ? await swarms.laneKeeper?.place(record) : .clean
        guard current(run) != nil, let record = swarms.record(id: run.swarm), isQuiet(record), !swarms.isAtWork(record) else { return }
        switch place {
        case nil: return waits(run, for: .retrying("git does not answer in its folder"))
        // What was committed there is not on the branch, and would not land.
        case .elsewhere(let head)?: return fail(run, LandingText.elsewhere(head, branch: lane.branch))
        // Files that nobody committed stay where they are. The tests say whether the rest works without them.
        case .clean?, .changed?: break
        }
        guard let tip = await git.tip("refs/heads/" + lane.branch, in: project) else {
            return waits(run, for: .retrying("git does not find its branch"))
        }
        guard current(run) != nil else { return }
        apply(.laneQuiet(tip: tip, waves: unlanded(run.intake) ?? run.waves), to: run.id)
    }

    // MARK: The turn

    /// The run that may use the landing worktree: the one that has it, else the one that waits longest. One
    /// that waits for the person gives it up.
    private func nextTurn() -> LandingRun? {
        let owner = book.turn.flatMap(run).flatMap { $0.needsFolder && !$0.needsYou ? $0 : nil }
        let next = owner ?? oldestFirst.first { ($0.stage == .queued || $0.needsFolder) && !$0.needsYou }
        if book.turn != next?.id { book.turn = next?.id }
        guard let next else { return nil }
        for run in book.runs where run.stage == .queued && run.id != next.id { waits(run, for: .turn(next.title)) }
        return next
    }

    /// Whether a run that gave up the turn may have it again now.
    func takeTurnBack(_ run: LandingRun) -> Bool {
        if let turn = book.turn, turn != run.id, let other = self.run(turn), other.needsFolder, !other.needsYou { return false }
        book.turn = run.id
        return true
    }

    /// One step. False when there is nothing more to do now.
    private func advance(_ run: LandingRun) async -> Bool {
        switch run.stage {
        case .queued: await takeMain(run)
        case .merging: await merge(run)
        case .conflict, .triage: ask(run)
        case .testing, .retesting, .testingMain: await test(run)
        case .waitingForMain: await land(run)
        case .draining, .fixing, .landed, .halted: false
        }
    }

    /// The settings, only if the person approved them as they are now. Else the landing stops and says so.
    func settings(for run: LandingRun) -> LaneSettings? {
        let why: String
        switch inputs.settings(project) {
        case .ready(let settings): return settings
        case .notSetUp: why = LandingText.notSetUp
        case .needsApproval: why = LandingText.needsApproval
        case .invalid(let reason): why = LandingText.invalidSettings(reason)
        }
        fail(run, why, until: .settings)
        return nil
    }

    /// The main branch, for a run that needs it now. It stops when there is none, and waits when git does not say.
    func main(for run: LandingRun) async -> String? {
        switch await swarms?.laneKeeper?.mainBranch(of: project) ?? .unknown {
        case .branch(let name): return name
        case .missing(let why): fail(run, why)
        case .unknown: waits(run, for: .retrying("git does not say which branch is main"))
        }
        return nil
    }

    private func takeMain(_ run: LandingRun) async -> Bool {
        guard settings(for: run) != nil, let main = await main(for: run) else { return false }
        guard let tip = await git.tip("refs/heads/" + main, in: project) else {
            waits(run, for: .retrying("git does not answer in the main checkout"))
            return false
        }
        guard current(run) != nil else { return true }
        apply(.turn(main: tip), to: run.id)
        return true
    }

    // MARK: The merge

    private func merge(_ run: LandingRun) async -> Bool {
        guard let source = run.source, let main = run.mainTip, let settings = settings(for: run) else { return false }
        guard isFolderFree() else { waits(run, for: .lastRun); return false }
        switch await prepareFolder(settings) {
        case .ready: break
        case .underWay: waits(run, for: .folder); return false
        case .failed(let why): fail(run, why); return false
        }
        guard current(run) != nil else { return true }
        waits(run, for: nil)
        commit()
        switch await git.build(main: main, lane: source, message: LandingText.message(run), in: landing) {
        case .built(let merge): apply(.built(merge, from: source, main: main), to: run.id)
        case .conflicts(let files): apply(.conflicted(files, from: source, main: main), to: run.id)
        case .nothingToLand: apply(.nothingToLand(from: source, main: main), to: run.id)
        case .failed(let why): return current(run) == nil ? true : stumble(run, why)
        }
        return true
    }

    enum FolderState: Equatable { case ready, underWay, failed(String) }

    /// How long git and the copies may take.
    private static let folderLimit: Duration = .seconds(600)

    /// The landing worktree, with what a lane gets: the copies, and the setup command. Both again once the
    /// project asks for others. Only for one who saw `isFolderFree`.
    private func prepareFolder(_ settings: LaneSettings) async -> FolderState {
        let wanted = (settings.copy.sorted() + [settings.setup ?? ""]).joined(separator: "\u{0}")
        if !FileManager.default.fileExists(atPath: landing + "/.git") { book.folder = nil }
        if let folder = book.folder, folder.made == wanted {
            guard let setup = folder.setup else { return .ready }
            switch gates.state(setup) {
            case .running: return .underWay
            case .finished(0): book.folder?.setup = nil; return .ready
            case .finished(let code): return again("the setup command of its folder failed with exit code \(code)")
            case .timedOut: return again("the setup command of its folder took longer than 3 hours")
            case .interrupted: return again("the setup command of its folder was cut off")
            }
        }
        if let why = await makeFolder(settings) { return .failed("its folder could not be made: " + why) }
        guard let command = settings.setup, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            book.folder = .init(made: wanted, setup: nil)
            return .ready
        }
        let environment = await testEnvironment()
        // What was approved a moment ago may have been changed by a pull.
        guard inputs.settings(project) == .ready(settings) else { return .underWay }
        do {
            let run = try gates.start(command, in: landing, environment: environment)
            book.tests.insert(run)
            book.folder = .init(made: wanted, setup: run)
            commit()
            return .underWay
        } catch { return .failed("the setup command of its folder could not start: \(error)") }
    }

    /// Retry runs the command again.
    private func again(_ why: String) -> FolderState { book.folder = nil; return .failed(why) }

    /// Answers why it could not, or nil. It gives up on a git that never answers.
    private func makeFolder(_ settings: LaneSettings) async -> String? {
        let (answers, answer) = AsyncStream.makeStream(of: String?.self)
        let work = Task { [worktrees = service.worktrees, project, landing] in
            do {
                try await worktrees.createLanding(checkout: project, path: landing, copy: settings.copy)
                answer.yield(nil)
            } catch { answer.yield(LaneKeeper.describe(error)) }
        }
        let timer = Task {
            guard (try? await Task.sleep(for: Self.folderLimit)) != nil else { return }
            answer.yield("git was not done after 10 minutes")
            work.cancel()
        }
        defer { timer.cancel() }
        for await first in answers { return first }
        return nil
    }

    /// No test and no setup has the folder any more. Asking is also what ends one that was told to end.
    func isFolderFree() -> Bool {
        book.tests = book.tests.filter { gates.state($0) == .running }
        return book.tests.isEmpty
    }
}
