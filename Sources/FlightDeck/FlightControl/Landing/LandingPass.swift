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
        ownersNow = nil
        refsNow = nil
        let time = countTime()
        await launched()
        // First: Turn Off stops the swarms too, and that must not read as a person's stop.
        guard service.isOn(project) else { turnOff(); watchIntegrator(time); return }
        follow()
        noteUsers()
        guard await isUpdateSettled() else {
            await lookAtResting()
            return endPass(time)
        }
        await goOn()
        await startDue()
        let isIdle = updating.isEmpty && !book.runs.contains { $0.stage != .halted }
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
        if !isIdle { refsNow = nil }
        await lookAtResting()
        endPass(time)
    }

    private func endPass(_ time: TimeInterval) {
        // Also what gives the shared stack back, once the last test is gone.
        _ = isFolderFree()
        outside()
        watchIntegrator(time)
        alarms()
        prune()
        commit()
        retireIntegrator()
    }

    // MARK: An update of main's checkout that did not end

    /// Whether no update of main's checkout is open. Git, the app or the Mac can stop in the middle of one, and
    /// then each of its files is compared with what main has, until all are that. Nothing here guesses who
    /// stopped it, and Flight Deck never changes one of these files itself.
    func isUpdateSettled() async -> Bool {
        guard var moving = book.moving else { return true }
        func wait(_ what: String) -> Bool {
            for run in book.runs where run.stage != .halted {
                // What it asked the person for can be a part of this, and waits too.
                if run.stage == .waitingForMain, run.needsYou { apply(.inTheWay(""), to: run.id) }
                waits(run, for: .retrying(what))
            }
            return false
        }
        // In an app swap the git of the app before goes on, and may simply finish.
        guard !service.inputs.isInUse(project) else { return wait(LandingText.gitStillWrites) }
        guard let has = await git.contains(moving.merge, in: "HEAD", checkout: project) else { return wait(LandingText.gitIsSilentThere) }
        if !has {
            var left: LandingLeft
            switch await git.left(moving.files, of: moving.merge, in: project) {
            case .left(let found): left = found
            case .silent: return wait(LandingText.gitIsSilentThere)
            case .failed(let words):
                // Git's own words, not a wait that nobody hears of.
                (moving.left, moving.unread) = (nil, LandingText.halfwayUnread(words))
                book.moving = moving
                stopHalfway()
                return false
            }
            // No git works there (`isInUse`), so a lock is a dead git's. One alone is believed after a while: a
            // git that took it before it wrote a file leaves nothing else.
            left.lock = await git.indexLock(in: project, olderThan: left.isEmpty ? Self.deadLockAge : 0)
            if !left.isEmpty || left.lock != nil {
                // What is not as main has it now. A file that was put back is not watched on, and an agent's own
                // edit of a file that git never reached is its own.
                (moving.left, moving.unread, moving.files) = (left, nil, left.files)
                book.moving = moving
                stopHalfway()
                return false
            }
        }
        book.moving = nil
        return true
    }

    /// How long a lock with no file beside it has been there before it is taken for a dead git's.
    private static let deadLockAge: TimeInterval = 30

    var halfwayText: String? {
        book.moving.flatMap { moving in moving.unread ?? moving.left.map { LandingText.halfway($0, branch: moving.branch) } }
    }

    /// Each landing of the project stands, and says so. The person is told once.
    private func stopHalfway() {
        guard let why = halfwayText else { return }
        for run in book.runs where run.stage != .halted {
            fail(run, why, until: .halfway, quietly: book.moving?.isTold == true)
            book.moving?.isTold = true
        }
        // As it is now, and whole: a reason is cut to one line elsewhere.
        for i in book.runs.indices where book[notes: book.runs[i].id].goesOnWith == .halfway { book.runs[i].reason = why }
        tellHalfwayWithoutARun(why)
    }

    /// No run carries it any more: its swarm was stopped while git wrote, and `follow` halted the run quietly. The
    /// files in main's checkout are still not as main has them, and nothing else would say so.
    private func tellHalfwayWithoutARun(_ why: String) {
        guard let moving = book.moving, moving.isTold != true, !book.runs.contains(where: { $0.stage != .halted }),
              let record = swarms?.records(forProject: project).last(where: { $0.laneRef?.branch == moving.branch }) else { return }
        book.moving?.isTold = true
        let title = record.intake.flatMap { swarms?.intakeTitle($0) } ?? moving.branch
        inputs.alert(record.id, project, "A landing stopped", LandingText.plain(title) + ": " + LandingText.stands(stopped: why))
    }

    /// The log of an intake that has no branch any more is kept as long as a person may look for it.
    private static let logsKeptFor: TimeInterval = 30 * 86_400

    private func prune() {
        var kept = Set((swarms?.records(forProject: project) ?? []).filter(\.isLaneMade).compactMap { $0.intake?.uuidString })
        kept.formUnion(book.runs.map(\.intake.uuidString) + [book.redMain?.intake.uuidString].compactMap { $0 })
        book.landed = book.landed.filter { kept.contains($0.key) }
        book.logs = book.logs.filter { intake, test in
            kept.contains(intake) || gates.startedAt(test).map { now.timeIntervalSince($0) < Self.logsKeptFor } ?? false
        }
        let branches = Set((swarms?.liveRecords(forProject: project) ?? []).compactMap { $0.laneRef?.branch })
        book.restingTold = book.restingTold.filter { branches.contains($0.key) }
        book.steppedBack = book.steppedBack.filter { branches.contains($0.key) }
        // A standstill is over once a landing is there again: the next one is told as well.
        for run in book.runs where book.restingTold[run.branch] == "standstill" { book.restingTold[run.branch] = nil }
        book.uncommitted = book.uncommitted.filter { branches.contains($0.key) }
        book.accepted = book.accepted.filter { kept.contains($0.key) }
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

    /// Puts right what the app before left, once. The first pass waits for it, and so does a landing that begins
    /// before that pass: the claims of its swarm wait meanwhile, or the next wave would begin first.
    func launched() async {
        if launching == nil {
            launching = Task { [weak self, service] in
                await self?.afterLaunch()
                withExtendedLifetime(service) {}
            }
        }
        await launching?.value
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
            case .settings?:
                let why = whyNot(readiness(of: run.branch))
                isOver = why == nil
                // It can be another reason by now, and the person acts on what the card says.
                if let why, let i = book.runs.firstIndex(where: { $0.id == run.id }) { book.runs[i].reason = LandingText.plain(why, places: places(run)) }
            case .halfway?: isOver = true
            case .branch?: isOver = await isBack(run)
            case .swarm?: isOver = swarms?.record(id: run.swarm).map { $0.state == .running || $0.state == .idle } ?? false
            case nil: isOver = false
            }
            guard isOver, let open = await openFixes(run), current(run) != nil else { continue }
            apply(.retry(open: open), to: run.id)
        }
    }

    private func isBack(_ run: LandingRun) async -> Bool { await git.branches(in: project)?.tips[run.branch] != nil }

    // MARK: Beginning

    /// `open`: the closed waves that are not noted as landed, each with its tasks.
    struct Progress: Equatable { var open: [Int: Set<String>], canWork: Bool }

    /// Nil while it is not known.
    private func progress(_ record: SwarmRecord) -> Progress? {
        guard let swarms, let intake = record.intake, let graph = graph(), let open = unlanded(intake) else { return nil }
        let hidden = swarms.code[project]?.hidden[record.id] ?? [:]
        let canWork = !isQuiet(record) || (record.filter.intakeTasks ?? []).contains { task in
            graph.beads[task]?.status == "in_progress"
                || (ReconcilePlanner.isReady(task, in: graph, hidden: hidden) && !record.held.contains(task))
        }
        return Progress(open: open, canWork: canWork)
    }

    private func startDue() async {
        for record in swarms?.liveRecords(forProject: project) ?? [] { await beginIfDue(record, with: await refs()) }
    }

    /// Also called between two passes, and beside one: `begin` looks again.
    /// `known`: what this pass read of the branches.
    func beginIfDue(_ record: SwarmRecord, with known: Refs? = nil) async {
        let halted = run(for: record)
        // While main is being written a wave can end too. One that halted over that is not begun again.
        guard book.moving == nil || halted == nil, record.hasWorktree, record.state == .running || record.state == .idle, let intake = record.intake,
              halted == nil || halted?.stage == .halted, let progress = progress(record) else { return }
        // Asked before git is: most passes end here.
        guard !progress.open.isEmpty || !progress.canWork else { return }
        func isDue(_ tip: String, _ open: Set<Int>) -> Bool {
            LandingPolicy.due(ahead: true, closedWaves: open, landedWaves: [], canWork: progress.canWork, tip: tip, halted: halted)
        }
        switch await standing(record, with: known) {
        // Nothing of a branch that is gone can land, and nothing of it did (`lookAtResting` says so).
        case nil, .gone?: return
        case .noMain(let why)?:
            let open = Set(progress.open.keys)
            // A landing that stopped is not replaced by one that stops again at once: it already told the person, it
            // may have stopped for another reason, and one that stopped for the settings goes on by itself when they
            // are ready (`goOn`). Only a lane with no landing begins one here, to say why it cannot.
            guard halted == nil, isDue("", open) else { return }
            var isReady = false
            if case .ready = readiness(of: record.laneRef?.branch ?? "") { isReady = true }
            begin(record, open, after: halted).map { fail($0, why, until: isReady ? nil : .settings) }
        case .landed?:
            // Somebody merged it by hand, or the wave changed no file. Or its work is somewhere else.
            if let halted, run(halted.id)?.stage == .halted { drop(halted) }
            // Asked again: what the pass read can be older than the last close.
            guard !progress.open.isEmpty, case .landed(let main)? = await standing(record), let files = await settledFiles(record), let found = await look(for: progress.open, of: intake, in: [main]),
                  !found.there.isEmpty, run(for: record) == nil, let branch = record.laneRef?.branch else { return }
            book.landed[intake.uuidString, default: []].formUnion(found.there)
            // Closed, and the branch has nothing of it. It can be what lies there (`lookAtResting`).
            if !files.isEmpty { book.uncommitted[branch] = files }
        case .ahead(let tip, let main)?:
            guard let found = await look(for: progress.open, of: intake, in: [tip, main]) else { return }
            guard isDue(tip, found.there) else { return }
            // Not while the one agent that is left waits for a task that this landing's hold would keep from being
            // claimed: it would step back at its first pass, and begin again at the next. Also while the agent that
            // takes that task is being started: the hold would stop that launch, and the step back would follow.
            if await standstill(record, ignoringStarts: true)?.waitsForItself == true { return }
            _ = begin(record, found.there, after: halted)
        }
    }

    /// What nobody committed in the folder of a branch that is quiet, with its folder on it. Nil for any other.
    private func settledFiles(_ record: SwarmRecord) async -> [String]? {
        func isCalm(_ record: SwarmRecord) -> Bool { isQuiet(record) && swarms?.isAtWork(record) == false }
        guard let lane = record.laneRef, isCalm(record) else { return nil }
        var files: [String] = []
        if swarms?.laneKeeper?.hasWorktree(lane.worktree) == true {
            switch await swarms?.laneKeeper?.place(record) {
            case nil, .elsewhere?: return nil
            case .clean?: break
            case .changed(let changed)?: files = changed
            }
        }
        return swarms?.record(id: record.id).map(isCalm) == true ? files : nil
    }

    /// What `look` found.
    struct Found {
        /// The waves whose every task is accounted for.
        var there: Set<Int> = []
        /// Tasks whose commit is on another branch only.
        var missing: [String] = []
        /// Tasks whose commit nobody could read yet: their folder is on no branch.
        var unread: [String] = []
    }

    /// Which of these waves have all their work in one of `tips`, by the commits that their tasks were closed at. A
    /// task counts for nothing when its close was not recorded, when its commit is on no branch any more (an amend
    /// or a rebase left it behind), or when a person said that it misses nothing. Nil when git could not say.
    func look(for waves: [Int: Set<String>], of intake: UUID?, in tips: [String]) async -> Found? {
        guard !waves.isEmpty else { return Found() }
        let accepted = intake.flatMap { book.accepted[$0.uuidString] } ?? []
        let unread = await inputs.unread(project, waves.values.reduce(into: []) { $0.formUnion($1) }).subtracting(accepted)
        let commits = Dictionary(inputs.closed(project).map { ($0.task, $0.commit) }) { $1 }
        var found = Found(there: Set(waves.keys), unread: unread.sorted())
        for (wave, tasks) in waves {
            for task in tasks.sorted() where !accepted.contains(task) {
                if unread.contains(task) { found.there.remove(wave); continue }
                guard let commit = commits[task] else { continue }
                var isThere = false
                for tip in tips where !isThere {
                    guard let has = await contains(commit, tip) else { return nil }
                    isThere = has
                }
                if isThere { continue }
                guard let isSomewhere = await git.isOnABranch(commit, in: project) else { return nil }
                guard isSomewhere else { continue }
                // Rebased or cherry-picked by hand, with its branch kept.
                for tip in tips where !isThere {
                    // No answer is not "no": the card would say that work is missing.
                    guard let same = await hasSameChanges(commit, tip) else { return nil }
                    isThere = same
                }
                if !isThere { found.there.remove(wave); found.missing.append(task) }
            }
        }
        found.missing.sort()
        return found
    }

    /// Nil when git could not say, and then it is asked again.
    private func hasSameChanges(_ commit: String, _ tip: String) async -> Bool? {
        let pair = "same " + commit + " " + tip
        if let known = contained[pair] { return known }
        guard let has = await git.hasSameChanges(as: commit, in: tip, checkout: project) else { return nil }
        contained[pair] = has
        return has
    }

    private func contains(_ commit: String, _ tip: String) async -> Bool? {
        let pair = commit + " " + tip
        if let known = contained[pair] { return known }
        guard let has = await git.contains(commit, in: tip, checkout: project) else { return nil }
        if contained.count > 500 { contained = [:] }
        contained[pair] = has
        return has
    }

    /// A lane with finished work that main lacks, and no landing open: the person sees "Landing" there, and has
    /// to see for what. Found in the pass, because the screens ask at each redraw.
    private func lookAtResting() async {
        var found: [String: WireLanding] = [:]
        for record in swarms?.records(forProject: project) ?? [] where record.keepsLane && run(for: record) == nil {
            guard let lane = record.laneRef else { continue }
            let standing = await standing(record, with: await refs())
            let waves = record.intake.flatMap(unlanded), tips = standing?.tips ?? []
            // Only what is known to be missing is said to be.
            let work = tips.isEmpty ? Found() : await look(for: waves ?? [:], of: record.intake, in: tips) ?? Found()
            if let files = book.uncommitted[lane.branch], let keeper = swarms?.laneKeeper, let place = await keeper.place(record) {
                // Not what the next wave's agents change there meanwhile.
                var left: [String] = []
                if case .changed(let now) = place { left = files.filter(now.contains) }
                book.uncommitted[lane.branch] = left.isEmpty ? nil : left
            }
            // A branch whose agents wait for each other has no landing (it stepped back, or does not begin): the card
            // says who waits for what, and it rings after `long` like any wait that nothing else ends.
            let stand = waves?.isEmpty == false && record.state != .stopped ? await standstill(record) : nil
            // Over: the next one rings again.
            if stand == nil, book.restingTold[lane.branch] == "standstill" { book.restingTold[lane.branch] = nil }
            // It moved on while git was asked.
            guard run(for: record) == nil, let now = swarms?.record(id: record.id), now.keepsLane,
                  let (line, needsYou, told) = rests(now, standing, work, hasWaves: waves?.isEmpty == false, standstill: stand) else { continue }
            let since = resting[lane.branch].flatMap { $0.line == line ? $0.since : nil } ?? self.now
            let isLong = self.now.timeIntervalSince(since) >= LandingWait.long
            found[lane.branch] = WireLanding(stage: LandingStage.queued.rawValue, line: line, since: since, needsYou: needsYou || isLong)
            // Only for what nothing else tells the person, and once.
            guard let notice = told ?? (stand != nil && isLong ? "standstill" : nil), book.restingTold[lane.branch] != notice else { continue }
            book.restingTold[lane.branch] = notice
            let title = record.intake.flatMap { swarms?.intakeTitle($0) } ?? lane.branch
            inputs.alert(record.id, project, "A landing waits for you", LandingText.plain(title) + ": " + line)
        }
        resting = found
        // A swarm that goes on hides this one's line, and a person has to hear of it once.
        for (branch, files) in book.uncommitted { tellUncommitted(branch, files) }
    }

    private func tellUncommitted(_ branch: String, _ files: [String]) {
        let told = "uncommitted"
        guard book.restingTold[branch] != told, let record = swarms?.liveRecords(forProject: project).first(where: { $0.laneRef?.branch == branch }) else { return }
        book.restingTold[branch] = told
        let title = record.intake.flatMap { swarms?.intakeTitle($0) } ?? branch
        inputs.alert(record.id, project, "A branch has uncommitted work", LandingText.plain(title) + ": " + LandingText.uncommitted(files))
    }

    /// What the card of a lane with no landing says, if its work waits for one. `told`: names what the person
    /// must be told of besides.
    private func rests(_ record: SwarmRecord, _ standing: Standing?, _ work: Found, hasWaves: Bool,
                       standstill: Standstill?) -> (line: String, needsYou: Bool, told: String?)? {
        guard let branch = record.laneRef?.branch else { return nil }
        let open = openTasks(record), isDone = open?.isEmpty == true, isLanded = standing?.isLanded == true
        if record.state != .stopped {
            if let why = halfwayText, hasWaves || (isDone && !isLanded) { return (LandingText.stands(stopped: why), true, nil) }
            if standing == .gone { return (LandingText.gone(branch), true, "gone") }
            // A swarm that paused itself says where the work is.
            if record.state != .paused || record.banner == nil {
                if !work.missing.isEmpty { return (LandingText.notThere(work.missing, branch: branch), true, "missing " + work.missing.joined(separator: " ")) }
                if !work.unread.isEmpty { return (LandingText.notKnownYet(work.unread), false, nil) }
            }
        }
        if let standstill, record.state != .stopped { return (LandingText.standstill(standstill.parts), false, nil) }
        if standing == .gone { return nil }
        guard open != nil else {
            // The first read takes a moment after the app started.
            let isLate = now.timeIntervalSince(service.startedAt) > SwarmService.tabsKnownAfter
            return isLate && !isLanded && (record.state == .running || record.state == .idle) && isQuiet(record) ? (LandingText.tasksUnknown, false, nil) : nil
        }
        if let files = book.uncommitted[branch], record.state != .stopped, record.state != .paused, isQuiet(record) { return (LandingText.uncommitted(files), false, nil) }
        guard isDone else { return nil }
        // With nothing new on its branch it is done, unless it stopped itself: the work can be on another branch
        // of its folder.
        let stoppedItself = record.state == .paused && record.banner != nil
        guard !isLanded || stoppedItself else { return nil }
        switch record.state {
        case .stopped: return (LandingText.waitsForRetry, true, nil)
        case .paused:
            // The pause that every start of the app begins with ends by itself.
            if record.banner == SwarmStore.restartBanner { return nil }
            return (record.banner.map(LandingText.waitsForYou) ?? LandingText.waitsForResume, true, nil)
        case .running, .idle, .draining:
            guard isQuiet(record) else { return nil }
            return (standing == nil ? LandingText.gitIsSilent : LandingText.notBegun, false, nil)
        }
    }

    /// `main` is main's tip then.
    enum Standing: Equatable {
        case ahead(tip: String, main: String), landed(main: String), gone, noMain(String)

        var tips: [String] {
            switch self {
            case .ahead(let tip, let main): [tip, main]
            case .landed(let main): [main]
            case .gone, .noMain: []
            }
        }
        var isLanded: Bool { if case .landed = self { true } else { false } }
    }

    /// The project's branches as git listed them.
    struct Refs { var branches: LandingGit.Branches? }

    /// Read once in a pass with nothing to do, for all its lanes. Only for what begins a landing and for what the
    /// card says: nothing that moves main goes by it.
    private func refs() async -> Refs {
        if let refsNow { return refsNow }
        let refs = Refs(branches: await git.branches(in: project))
        refsNow = refs
        return refs
    }

    /// How a lane's branch stands to main. Nil when git could not say. Asks git again unless it gets a reading.
    func standing(_ record: SwarmRecord, with known: Refs? = nil) async -> Standing? {
        guard let lane = record.laneRef, let keeper = swarms?.laneKeeper else { return nil }
        var refs = known
        if refs == nil { refs = Refs(branches: await git.branches(in: project)) }
        guard let branches = refs?.branches else { return nil }
        switch keeper.mainBranch(of: project, among: branches) {
        case .unknown:
            if case .invalid(let why) = readiness(of: lane.branch) { return .noMain(LandingText.invalidSettings(why)) }
            return nil
        case .missing(let why): return .noMain(why)
        // The card says that it waits for the person, not that git does not answer.
        case .unapproved(let why): return .noMain(why)
        case .branch(let main):
            guard let mainTip = branches.tips[main] else { return nil }
            guard let tip = branches.tips[lane.branch] else { return .gone }
            let pair = tip + " " + mainTip
            if aheadOf[pair] == nil {
                guard let isOnMain = await git.contains(tip, in: mainTip, checkout: project) else { return nil }
                if aheadOf.count > 50 { aheadOf = [:] }
                aheadOf[pair] = !isOnMain
            }
            return aheadOf[pair] == true ? .ahead(tip: tip, main: mainTip) : .landed(main: mainTip)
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
        run.fixRounds = halted?.fixRounds ?? book.steppedBack[lane.branch] ?? 0
        book.steppedBack[lane.branch] = nil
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
            // Every agent left has stopped to wait: nothing works, so nothing here ends by itself.
            if let stand = await standstill(record), current(run) != nil {
                // The task it waits for is of this lane, and this landing's hold keeps it from being claimed.
                if stand.waitsForItself { return stepBack(run, for: stand) }
                return waits(run, for: .stopped(stand.parts))
            }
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
        guard let branches = await git.branches(in: project) else { return waits(run, for: .retrying("git does not answer in the main checkout")) }
        guard let tip = branches.tips[lane.branch] else { return fail(run, LandingText.branchIsGone(lane.branch), until: .branch) }
        var tips = [tip]
        if case .branch(let main)? = await swarms.laneKeeper?.mainBranch(of: project), let mainTip = branches.tips[main] { tips.append(mainTip) }
        guard let found = await look(for: unlanded(run.intake) ?? [:], of: run.intake, in: tips) else {
            return waits(run, for: .retrying("git does not say what its branch has"))
        }
        guard current(run) != nil else { return }
        var left: [String] = []
        if case .changed(let files)? = place { left = files }
        apply(.laneQuiet(tip: tip, waves: found.there), to: run.id)
        if self.run(run.id)?.stage == .queued {
            book[notes: run.id].left = left
            book.uncommitted[lane.branch] = nil
        }
    }

    // MARK: The turn

    /// The run that may use the landing worktree: the one that has it, else the one that waits longest. One
    /// that waits for the person gives it up.
    private func nextTurn() -> LandingRun? {
        let owner = book.turn.flatMap(run).flatMap { $0.needsFolder && !$0.needsYou ? $0 : nil }
        let next = owner ?? oldestFirst.first { ($0.stage == .queued || $0.needsFolder) && !$0.needsYou }
        if book.turn != next?.id { book.turn = next?.id }
        guard let next else { return nil }
        // One that waits for main is here when the person did what it asked, and another has the turn.
        for run in book.runs where (run.stage == .queued || run.needsFolder) && !run.needsYou && run.id != next.id { waits(run, for: .turn(next.title)) }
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
        let readiness = readiness(of: run.branch)
        if case .ready(let settings) = readiness { return settings }
        whyNot(readiness).map { fail(run, $0, until: .settings) }
        return nil
    }

    private func whyNot(_ readiness: LaneReadiness) -> String? {
        switch readiness {
        case .ready: nil
        case .notSetUp: LandingText.notSetUp
        case .needsApproval: LandingText.needsApproval
        case .invalid(let reason): LandingText.invalidSettings(reason)
        }
    }

    /// The main branch, for a run that needs it now. It stops when there is none, and waits when git does not say.
    func main(for run: LandingRun) async -> String? {
        switch await swarms?.laneKeeper?.mainBranch(of: project) ?? .unknown {
        case .branch(let name): return name
        case .missing(let why): fail(run, why)
        case .unknown: waits(run, for: .retrying("git does not say which branch is main"))
        case .unapproved(let why): fail(run, why, until: .settings)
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
        if let user = folderUser() { waits(run, for: user); return false }
        switch await prepareFolder(settings, for: run) {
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
    private func prepareFolder(_ settings: LaneSettings, for run: LandingRun) async -> FolderState {
        let wanted = (settings.copy.sorted() + [settings.setup ?? ""]).joined(separator: "\u{0}")
        if !FileManager.default.fileExists(atPath: landing + "/.git") { book.folder = nil }
        if let folder = book.folder, folder.made == wanted {
            guard let setup = folder.setup else { return .ready }
            switch gates.state(setup) {
            case .running: return .underWay
            case .finished(0): book.folder?.setup = nil; return .ready
            case .finished(let code):
                if let why = gates.whyNothingRan(setup) { return again("the setup command of its folder did not run" + (why.isEmpty ? "" : ": " + why)) }
                return again("the setup command of its folder failed with exit code \(code)")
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
        guard readiness(of: run.branch) == .ready(settings) else { return .underWay }
        do {
            let test = try gates.start(command, in: landing, environment: environment)
            book.tests.insert(test)
            book.folder = .init(made: wanted, setup: test)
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

    /// Who is at work in the landing folder while a test runs there. `test` asks for it at the end.
    private func noteUsers() {
        guard let test = book.runs.lazy.compactMap(awaited).first, let worker = service.helper?.atWorkForSure(project: project), gates.state(test) == .running else { return }
        users[test] = worker.name
    }

    /// Who still uses the landing folder, or nil. Two at once would put files of one branch into the merge of
    /// another, or change them under a test.
    func folderUser() -> LandingWait.What? {
        guard isFolderFree() else { return .lastRun }
        if !hasNoOrphan {
            guard !service.inputs.isInUse(landing) else { return .lastRun }
            hasNoOrphan = true
        }
        return service.helper?.atWork(project: project).map { .integrator($0.name) }
    }
}
