import Foundation
import IntakeKit

/// The last step: main's checkout, where people and agents have uncommitted work in the files that the
/// landing changes. It waits for them, asks them, and only then moves main.
extension ProjectLandings {
    /// When the agents in the way are asked to commit, and how long new edits of the files are stopped.
    /// Counted from when the merge first waited for main, over every rebuild.
    static let askAfter: TimeInterval = 5 * 60
    static let holdFor: TimeInterval = 30 * 60

    /// False when there is nothing more to do now. Also for a run that waits for the person, at each pass: it
    /// goes on by itself once nothing is in the way.
    func land(_ run: LandingRun) async -> Bool {
        // It can have waited for hours. What was approved then says nothing now.
        guard let merge = run.merge, let mainTip = run.mainTip, let settings = settings(for: run) else { return false }
        guard !run.gates.isEmpty, isTested(run, with: settings.gate) else {
            apply(.retest(of: merge), to: run.id)
            return true
        }
        guard let main = await main(for: run) else { return false }
        func retry(_ what: String) -> Bool { waits(run, for: .retrying(what)); return false }
        guard let tip = await git.tip("refs/heads/" + main, in: project) else { return retry("git does not answer in the main checkout") }
        if tip != mainTip {
            // Landed, and the app quit before it noted that. Asked for the merge first: git calls a commit that
            // it does not know contained.
            if await git.tip(merge, in: project) != nil, await git.contains(merge, in: tip, checkout: project) == true {
                landed(run, merge)
                return true
            }
            return await rebuild(run, merge: merge, from: mainTip, to: tip)
        }
        guard let paths = await git.changed(from: mainTip, to: merge, in: project) else { return retry("git does not say which files it changes") }
        let files = paths.sorted(), ignoresCase = CheckoutPath.ignoresCase(project)
        func fold(_ path: String) -> String { ignoresCase ? path.lowercased() : path }
        guard let waiting = current(run) else { return true }

        // New edits stop first. After that the files can only get cleaner, but for a shell.
        let since = waiting.waitingSince ?? now, isLate = waited(run.id) >= Self.holdFor
        if isLate { book[notes: run.id].letGo = true }
        locks.hold(LandingHold(run: run.id, branch: run.branch, paths: paths, since: since), project: project)
        defer { if self.run(run.id) == nil || book[notes: run.id].letGo { locks.endHold(run: run.id, project: project) } }
        guard let dirty = await service.checkout.dirty(files, in: project) else { return retry("git does not say what is changed in the main checkout") }
        guard current(run) != nil else { return true }
        guard let held = locks.holders(of: files, lane: LockHolder.mainLane, project: project) else { return retry("the file locks are not known") }

        // A lock on a clean file counts too: its agent is about to edit it, or said by hand that it is theirs.
        // That of an edit ends by itself two minutes later.
        func holds(_ entry: LockEntry, _ file: String) -> Bool {
            fold(entry.resource) == fold(file) || Glob.matches(fold(entry.resource), fold(file))
        }
        let unheld = files.filter { file in dirty.contains(file) && !held.contains { holds($0, file) } }
        let holders = Dictionary(grouping: held, by: \.holder.session).values
            .map { entries in (session: entries[0].holder.session, agent: entries[0].holder.agentName, files: files.filter { file in entries.contains { holds($0, file) } }) }
            .filter { !$0.files.isEmpty }.sorted { $0.agent < $1.agent }
        let named = holders.map { LandingWait.Holder(agent: $0.agent, files: $0.files) }
        guard unheld.isEmpty else { return isInTheWay(run, .unheld, LandingText.unheld(unheld)) }
        guard holders.isEmpty else {
            waits(run, for: .files(named))
            if isLate { return isInTheWay(run, .late, LandingText.late(named)) }
            apply(.inTheWay(""), to: run.id)
            if waited(run.id) >= Self.askAfter { holders.forEach { askToCommit($0.session, $0.files, run) } }
            return false
        }

        guard readiness(of: run.branch) == .ready(settings) else { return true }
        // Nothing may come between the look and this. Git itself refuses what changed in that moment.
        book.moving = .init(files: files, branch: run.branch, merge: merge)
        commit()
        let answer = await git.land(merge, branch: main, checkout: project)
        switch answer {
        // Git can have stopped anywhere, or still be at it. Its files say which (`isUpdateSettled`).
        // `.mainMoved` too: it is also the answer to a merge that failed, after it wrote a part.
        case .partly, .failed, .mainMoved:
            guard await isUpdateSettled() else { return false }
            // By main's own name: the checkout may have changed to another branch in that moment.
            if await git.isIn(merge, "refs/heads/" + main, in: project) == true { landed(run, merge); return true }
        // It refused before it wrote anything.
        case .landed, .busy, .inTheWay, .wrongBranch: book.moving = nil
        }
        switch answer {
        case .landed:
            landed(run, merge)
            return true
        case .mainMoved: return current(run) != nil
        case .busy: return retry("another git command is running in the main checkout")
        case .inTheWay(let words): return isInTheWay(run, .inTheWay, LandingText.inTheWay(LandingText.files(inWords: words), words: words))
        case .wrongBranch(let other): return isInTheWay(run, .wrongBranch, LandingText.wrongBranch(other, main: main))
        // Its files are as they were already.
        case .partly: return retry(LandingText.gitIsSilentThere)
        case .failed(let why): return current(run) == nil ? true : stumble(run, why)
        }
    }

    /// Always false: the next pass looks again.
    private func isInTheWay(_ run: LandingRun, _ asks: LandingNotes.Asks, _ what: String) -> Bool {
        waits(run, for: nil)
        book[notes: run.id].asks = asks
        apply(.inTheWay(LandingText.plain(what, places: places(run))), to: run.id)
        return false
    }

    /// Main has the merge, whatever became of the run meanwhile: one that was stopped in that moment must not
    /// land again.
    private func landed(_ run: LandingRun, _ merge: String) {
        if let now = self.run(run.id), now.stage == .waitingForMain, now.merge == merge { apply(.landed(merge), to: run.id) } else { finish(run) }
    }

    private func rebuild(_ run: LandingRun, merge: String, from old: String, to new: String) async -> Bool {
        // What is not known counts as ours: it costs a test, and the other way main gets untested work.
        var touches = true
        if await git.contains(old, in: new, checkout: project) == true, let theirs = await git.changed(from: old, to: new, in: project),
           let ours = await git.changed(from: old, to: merge, in: project) {
            let ignoresCase = CheckoutPath.ignoresCase(project)
            func fold(_ paths: Set<String>) -> Set<String> { ignoresCase ? Set(paths.map { $0.lowercased() }) : paths }
            touches = !fold(theirs).isDisjoint(with: fold(ours))
        }
        guard current(run) != nil else { return false }
        guard takeTurnBack(run) else {
            // What it asked the person for is done, or of an older main. It goes on with the turn (`nextTurn`).
            apply(.inTheWay(""), to: run.id)
            if let turn = book.turn.flatMap(self.run) { waits(run, for: .turn(turn.title)) }
            return false
        }
        apply(.mainMoved(to: new, touchesOurs: touches), to: run.id)
        return true
    }

    /// Once each. Aside, because a message can wait for the agent's composer.
    private func askToCommit(_ session: UUID, _ files: [String], _ run: LandingRun) {
        guard !book[notes: run.id].told.contains(session), telling.insert(session).inserted else { return }
        let text = LandingText.askToCommit(branch: run.branch, files: files)
        aside { [weak self, inputs] in
            let has = await inputs.message(session, text)
            guard let self else { return }
            telling.remove(session)
            guard has, self.run(run.id) != nil else { return }
            book[notes: run.id].told.insert(session)
            commit()
        }
    }
}
