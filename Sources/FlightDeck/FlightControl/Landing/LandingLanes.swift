import Foundation
import IntakeKit

/// Main into the lanes: after a landing, and where a task waits for code that is on main.
extension ProjectLandings {
    func updateLanes() async {
        guard let swarms else { return }
        for record in swarms.liveRecords(forProject: project) {
            guard let lane = record.laneRef, record.hasWorktree else { continue }
            let landed = updating.contains(lane.branch)
            // Once its tip is taken for a landing, a merge of main on top would have to land as well. While the
            // landing only drains the tip is not taken yet, and an agent that stopped for code that main has is
            // what keeps the lane from being quiet: only that route is open then (`waitsForMain`).
            let isDraining = run(for: record).map { $0.holdsClaims && !$0.holdsLaneTip } == true
            if let run = run(for: record), run.holdsLaneTip { continue }
            // Quiet also after its own landing: while that waited for the person, the lane went on, and main would
            // change the code under its agents.
            if !isDraining, book.behind.contains(lane.branch), isQuiet(record), !swarms.isAtWork(record) {
                await bringMain(into: record, lane)
            } else if let stopped = await waitsForMain(record, onlyForStopped: isDraining) {
                await bringMain(into: record, lane, tell: stopped, isDraining: isDraining)
            }
            if landed {
                updating.remove(lane.branch)
                outside()
            }
        }
        let kept = Set(swarms.records(forProject: project).filter(\.isLaneMade).compactMap { $0.laneRef?.branch })
        updating.formIntersection(kept)
        toldStopped = toldStopped.filter { kept.contains($0.key) }
        conflictFiles = conflictFiles.filter { kept.contains($0.key) }
        book.behind.formIntersection(kept)
        commit()
    }

    /// Whether a task here waits for code that main has and this lane does not: nil when none does, else the stopped
    /// agents that wait for it. Code that is still on another lane is no reason: main would be merged in at each of
    /// its commits, for nothing.
    /// `onlyForStopped`: the lane's landing drains, so no new task is to start and only an agent that stopped counts.
    private func waitsForMain(_ record: SwarmRecord, onlyForStopped: Bool) async -> [UUID]? {
        var hidden: [String] = onlyForStopped ? [] : (swarms?.code[project]?.hidden[record.id] ?? [:]).values.filter { !$0.unsure }.map(\.prerequisite)
        // An agent that stopped for work that is not done holds its lane busy, so main would never come in by the
        // other way, and the waker wakes it only once the code is there. Only for the tasks that it names or depends
        // on, as the waker reads them (a stop for a person alone names none), and not under another agent that works:
        // its next build or test must not meet two states of the source. It waits for the next quiet moment.
        var waiting: [UUID: Set<String>] = [:]
        if let swarms, !swarms.isAtWork(record) {
            waiting = await swarms.stoppedAgentsWaiting(for: Set(inputs.closed(project).map(\.task)), swarm: record)
            hidden += waiting.values.joined()
        }
        guard !hidden.isEmpty, case .branch(let main)? = await swarms?.laneKeeper?.mainBranch(of: project) else { return nil }
        var onMain: Set<String> = []
        for done in inputs.closed(project) where hidden.contains(done.task) {
            if await git.contains(done.commit, in: "refs/heads/" + main, checkout: project) == true { onMain.insert(done.task) }
        }
        guard !onMain.isEmpty else { return nil }
        return waiting.filter { !$0.value.isDisjoint(with: onMain) }.map(\.key)
    }

    /// Typed once for each cause, and only when it went. `why` is asked for each agent: a lock that the agent holds
    /// itself is not "another agent".
    private func tell(_ stopped: [UUID], _ branch: String, why: (UUID) -> LandingText.MainStays) {
        for session in stopped {
            let why = why(session)
            let key = "\(session) \(why)"
            guard toldStopped[branch]?.contains(key) != true, swarms?.sendText(LandingText.mainDidNotCome(why), session) == nil else { continue }
            toldStopped[branch, default: []].insert(key)
        }
    }

    private func bringMain(into record: SwarmRecord, _ lane: LaneRef, tell stopped: [UUID] = [], isDraining: Bool = false) async {
        guard case .branch(let name)? = await swarms?.laneKeeper?.mainBranch(of: project) else { return }
        let main = "refs/heads/" + name
        guard let mainTip = await git.tip(main, in: project), let tip = await git.tip("HEAD", in: lane.worktree),
              conflicted[lane.branch] != [tip, mainTip], let base = await git.base(tip, mainTip, in: project) else { return }
        if base == mainTip { book.behind.remove(lane.branch); return }
        // Not under an agent that has one of these files open, also when a shell changed it.
        guard let paths = await git.changed(from: base, to: mainTip, in: project)?.sorted(),
              let dirty = await service.checkout.dirty(paths, in: lane.worktree),
              let held = locks.holders(of: paths, lane: lane.branch, project: project) else { return }
        // The agent that waits is told, and tries again at the next quiet moment: it has no turn of its own to find out.
        guard dirty.isEmpty, held.isEmpty else {
            tell(stopped, lane.branch) { session in
                guard dirty.isEmpty else { return .changedHere(dirty.sorted()) }
                let others = held.filter { $0.holder.session != session }
                return others.isEmpty ? .heldByYou(Set(held.map(\.resource)).sorted()) : .held(Set(others.map(\.resource)).sorted())
            }
            return
        }
        guard service.isOn(project), run(for: record)?.holdsLaneTip != true else { return }
        // Asked again: br and git took time, and a person may have answered the stopped agent meanwhile. Its build
        // must not meet main coming in. (A lane with no stopped agent here is quiet by the rule that sent it.)
        guard stopped.isEmpty || swarms?.isAtWork(swarms?.record(id: record.id) ?? record) == false else { return }
        switch await git.update(lane: lane.worktree, branch: lane.branch, main: name) {
        case .upToDate, .updated:
            book.behind.remove(lane.branch)
            conflictFiles[lane.branch] = nil
        // Its next landing meets the same conflict, and there the Integrator settles it. While the landing drains it
        // waits for this agent, so the agent is the one who has to.
        case .conflicts(let files):
            conflicted[lane.branch] = [tip, mainTip]
            conflictFiles[lane.branch] = files
            tell(stopped, lane.branch) { _ in isDraining ? .conflictsHoldingLanding(files) : .conflicts(files) }
        case .busy: break
        case .partly(let files):
            book.behind.remove(lane.branch)
            let why = "Main could not be brought into its folder: git stopped halfway, and a part is in " + LandingText.list(files)
            swarms?.controller(id: record.id)?.pause(because: why)
            inputs.alert(record.id, project, "A branch needs you", why)
        }
    }

    // MARK: Agents that wait for each other

    /// A lane in which nothing works: every agent that is left has stopped (`WAITING:` or `BLOCKED:`).
    struct Standstill: Equatable {
        /// One sentence for each agent that waits, and for what (`LandingText.stoppedAgent`). It includes agents of
        /// other branches that wait for a finished task of this one that is not on main.
        var parts: [String]
        /// One of them waits for an open task of this same lane. The landing's hold keeps that task from being
        /// claimed, so neither ends: the landing steps back, and does not begin while this holds.
        var waitsForItself: Bool
    }

    /// Nil while any agent works or is being started, or while br or the task graph cannot say. `ignoringStarts`:
    /// an agent that is being started does not count (see `beginIfDue`).
    func standstill(_ record: SwarmRecord, ignoringStarts: Bool = false) async -> Standstill? {
        guard let swarms, let intake = record.intake, let graph = graph(),
              let stopped = await swarms.stoppedAgents(of: record, among: Set(graph.beads.keys), ignoringStarts: ignoringStarts) else { return nil }
        let owners = owners, open = Set(openTasks(record) ?? [])
        func title(_ task: String) -> String { graph.beads[task]?.title ?? task }
        func intakeTitle(_ id: UUID?) -> String? { id.flatMap { swarms.intakeTitle($0) } }
        func sortKey(_ id: UUID?) -> String { id == nil ? "" : "1" + (intakeTitle(id) ?? "") }
        var parts: [String] = [], waitsForItself = false
        for agent in stopped {
            var wanted = agent.wanted ?? []
            waitsForItself = waitsForItself || !wanted.isDisjoint(with: open)
            // A finished task whose code is in the agent's checkout is nothing that it waits for: most tasks after the
            // first wave depend on one. Only a closed task that has not reached the checkout stays in the sentence.
            let closed = wanted.filter { graph.beads[$0].map { IntakeDisplayStatus.isClosed($0.status) } ?? false }
            if !closed.isEmpty { wanted = wanted.subtracting(closed).union(await swarms.codeNotThere(closed, swarm: record)) }
            guard !wanted.isEmpty else { parts.append(LandingText.stoppedAgent(agent.name, waitsFor: [])); continue }
            // Said once for each intake whose tasks they are: the lane's own first.
            let byOwner = Dictionary(grouping: wanted.sorted()) { owners[$0] == intake ? nil : owners[$0] }
            for owner in byOwner.keys.sorted(by: { sortKey($0) < sortKey($1) }) {
                parts.append(LandingText.stoppedAgent(agent.name, waitsFor: (byOwner[owner] ?? []).map(title),
                                                      note: intakeTitle(owner).map { "of " + $0 }))
            }
        }
        // Where main and the branch met and could not be merged, which the landing cannot settle meanwhile.
        if let lane = record.laneRef, let files = conflictFiles[lane.branch], !files.isEmpty { parts.append(LandingText.conflictPart(files)) }
        // The other side of a circle: an agent of another branch that waits for what this branch finished and main
        // does not have yet. Only the landing of this branch can end that.
        let mine = Set(graph.beads.values.filter { owners[$0.id] == intake && IntakeDisplayStatus.isClosed($0.status) }.map(\.id))
        if !mine.isEmpty {
            for other in swarms.liveRecords(forProject: project) where other.id != record.id {
                for agent in await swarms.stoppedWants(in: other, among: mine) {
                    guard let wanted = agent.wanted, !wanted.isEmpty else { continue }
                    let notThere = await swarms.codeNotThere(wanted, swarm: other)
                    guard !notThere.isEmpty else { continue }
                    let name = intakeTitle(other.intake).map { "\(agent.name) of \($0)" } ?? agent.name
                    parts.append(LandingText.stoppedAgent(name, waitsFor: notThere.sorted().map(title), note: "which this branch finished and has not landed"))
                }
            }
        }
        return Standstill(parts: parts, waitsForItself: waitsForItself)
    }

    /// The landing waits for an agent that waits for a task of this lane, which its own hold keeps from being claimed.
    /// Taken back so that the lane claims again; it begins again once an agent works (`beginIfDue`).
    func stepBack(_ run: LandingRun, for stand: Standstill) {
        guard current(run) != nil else { return }
        log(.lane, LandingText.tookBack(run, stand.parts), run)
        // The rounds of fixes are the branch's, not the landing's: the next one goes on from them (`begin`).
        if run.fixRounds > 0 { book.steppedBack[run.branch] = run.fixRounds }
        drop(run)
        outside()
        commit()
    }
}
