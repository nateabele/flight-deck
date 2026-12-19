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
            } else if await waitsForMain(record) {
                await bringMain(into: record, lane)
            }
            if landed {
                updating.remove(lane.branch)
                outside()
            }
        }
        let kept = Set(swarms.records(forProject: project).filter(\.isLaneMade).compactMap { $0.laneRef?.branch })
        updating.formIntersection(kept)
        book.behind.formIntersection(kept)
        commit()
    }

    /// Whether a task here waits for code that main has and this lane does not. Code that is still on another
    /// lane is no reason: main would be merged in at each of its commits, for nothing.
    private func waitsForMain(_ record: SwarmRecord) async -> Bool {
        var hidden = (swarms?.code[project]?.hidden[record.id] ?? [:]).values.filter { !$0.unsure }.map(\.prerequisite)
        // An agent that stopped for work that is not done holds its lane busy, so main would never come in by the
        // other way, and the waker wakes it only once the code is there. Which task it waits for is the waker's
        // to say; any closed task whose code this lane lacks is asked for, and only main's commits count below.
        if let swarms, record.agents.contains(where: { $0.state == .working && swarms.isStopped($0.session) }) {
            hidden += await swarms.codeNotThere(Set(inputs.closed(project).map(\.task)), swarm: record)
        }
        guard !hidden.isEmpty, case .branch(let main)? = await swarms?.laneKeeper?.mainBranch(of: project) else { return false }
        let commits = inputs.closed(project).filter { hidden.contains($0.task) }.map(\.commit)
        for commit in Set(commits) {
            if await git.contains(commit, in: "refs/heads/" + main, checkout: project) == true { return true }
        }
        return false
    }

    private func bringMain(into record: SwarmRecord, _ lane: LaneRef) async {
        guard case .branch(let name)? = await swarms?.laneKeeper?.mainBranch(of: project) else { return }
        let main = "refs/heads/" + name
        guard let mainTip = await git.tip(main, in: project), let tip = await git.tip("HEAD", in: lane.worktree),
              conflicted[lane.branch] != [tip, mainTip], let base = await git.base(tip, mainTip, in: project) else { return }
        if base == mainTip { book.behind.remove(lane.branch); return }
        // Not under an agent that has one of these files open, also when a shell changed it.
        guard let paths = await git.changed(from: base, to: mainTip, in: project)?.sorted(),
              let dirty = await service.checkout.dirty(paths, in: lane.worktree), dirty.isEmpty,
              locks.holders(of: paths, lane: lane.branch, project: project)?.isEmpty == true,
              service.isOn(project), run(for: record)?.holdsClaims != true else { return }
        switch await git.update(lane: lane.worktree, branch: lane.branch, main: name) {
        case .upToDate, .updated: book.behind.remove(lane.branch)
        // Its next landing meets the same conflict, and there the Integrator settles it.
        case .conflicts: conflicted[lane.branch] = [tip, mainTip]
        case .busy: break
        case .partly(let files):
            book.behind.remove(lane.branch)
            let why = "Main could not be brought into its folder: git stopped halfway, and a part is in " + LandingText.list(files)
            swarms?.controller(id: record.id)?.pause(because: why)
            inputs.alert(record.id, project, "A branch needs you", why)
        }
    }
}
