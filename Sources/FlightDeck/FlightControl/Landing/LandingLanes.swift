import Foundation
import IntakeKit

/// Main into the lanes: after a landing, and where a task waits for code that is on main.
extension ProjectLandings {
    func updateLanes() async {
        guard let swarms else { return }
        for record in swarms.liveRecords(forProject: project) {
            guard let lane = record.laneRef, record.hasWorktree else { continue }
            let landed = updating.contains(lane.branch)
            // While a landing holds it, its tip is taken. A merge of main on top would have to land as well.
            if let run = run(for: record), run.holdsClaims { continue }
            // Quiet also after its own landing: while that waited for the person, the lane went on, and main would
            // change the code under its agents.
            if book.behind.contains(lane.branch), isQuiet(record), !swarms.isAtWork(record) {
                await bringMain(into: record, lane)
            } else if let stopped = await waitsForMain(record) {
                await bringMain(into: record, lane, tell: stopped)
            }
            if landed {
                updating.remove(lane.branch)
                outside()
            }
        }
        let kept = Set(swarms.records(forProject: project).filter(\.isLaneMade).compactMap { $0.laneRef?.branch })
        updating.formIntersection(kept)
        toldStopped = toldStopped.filter { kept.contains($0.key) }
        book.behind.formIntersection(kept)
        commit()
    }

    /// Whether a task here waits for code that main has and this lane does not: nil when none does, else the stopped
    /// agents that wait for it. Code that is still on another lane is no reason: main would be merged in at each of
    /// its commits, for nothing.
    private func waitsForMain(_ record: SwarmRecord) async -> [UUID]? {
        var hidden = (swarms?.code[project]?.hidden[record.id] ?? [:]).values.filter { !$0.unsure }.map(\.prerequisite)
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

    /// Typed once for each cause, and only when it went.
    private func tell(_ stopped: [UUID], _ branch: String, why: LandingText.MainStays) {
        for session in stopped {
            let key = "\(session) \(why)"
            guard toldStopped[branch]?.contains(key) != true, swarms?.sendText(LandingText.mainDidNotCome(why), session) == nil else { continue }
            toldStopped[branch, default: []].insert(key)
        }
    }

    private func bringMain(into record: SwarmRecord, _ lane: LaneRef, tell stopped: [UUID] = []) async {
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
            tell(stopped, lane.branch, why: dirty.isEmpty ? .held(Set(held.map(\.resource)).sorted()) : .changedHere(dirty.sorted()))
            return
        }
        guard service.isOn(project), run(for: record)?.holdsClaims != true else { return }
        switch await git.update(lane: lane.worktree, branch: lane.branch, main: name) {
        case .upToDate, .updated: book.behind.remove(lane.branch)
        // Its next landing meets the same conflict, and there the Integrator settles it.
        case .conflicts(let files):
            conflicted[lane.branch] = [tip, mainTip]
            tell(stopped, lane.branch, why: .conflicts(files))
        case .busy: break
        case .partly(let files):
            book.behind.remove(lane.branch)
            let why = "Main could not be brought into its folder: git stopped halfway, and a part is in " + LandingText.list(files)
            swarms?.controller(id: record.id)?.pause(because: why)
            inputs.alert(record.id, project, "A branch needs you", why)
        }
    }
}
