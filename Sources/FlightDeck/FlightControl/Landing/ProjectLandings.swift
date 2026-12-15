import FleetKit
import Foundation
import IntakeKit

/// The landings of one project: the saved book, the events that move its runs, and what must be true outside
/// for each state (`outside`).
///
/// Re-entrancy: git, the tests, br and the Integrator are asked with an `await`, and anything can happen in
/// it: a stop, a Retry, an answer, Turn Off. So a run is looked up again after each one (`current`), and
/// `LandingPolicy` ignores an event that is about another merge. Nothing else may be assumed.
///
/// The steps are in the other files: `LandingPass` (which landing, when, and the merge), `LandingGate` (the
/// tests), `LandingFiles` (main's checkout), `LandingLanes` (main back into the lanes), `LandingAnswers`
/// (what comes from outside).
@MainActor
final class ProjectLandings {
    let project: String
    unowned let service: LandingService
    var book: LandingBook
    private var saved: LandingBook

    /// The folder for merges and tests.
    var landing: String { LaneNames.landing(checkout: project) }
    var url: URL { URL(fileURLWithPath: project, isDirectory: true) }
    var swarms: SwarmService? { service.swarms }
    var git: LandingGit { service.git }
    var gates: GateRunner { service.gates }
    var locks: LockService { service.locks }
    var inputs: LandingService.Inputs { service.inputs }
    var now: Date { service.now() }

    /// Run → the question that was put to the Integrator, or is on its way.
    var asked: [UUID: String] = [:]
    /// Agents that are being asked to commit.
    var telling: Set<UUID> = []
    /// Branches that a landing just changed main for. Their hold stays until main is in them.
    var updating: Set<String> = []
    /// Branch → the two tips that conflicted, so that nobody asks again until one moves.
    var conflicted: [String: [String]] = [:]
    /// What the log of a test run said, by run and pattern.
    var readings: [String: GateResult] = [:]
    /// Lane and main → whether the lane has commits that main lacks.
    var aheadOf: [String: Bool] = [:]
    var isFirst = true
    /// Tasks that an agent closed, and when. The read of all tasks that the waves come from can be older.
    var justClosed: [String: Date] = [:]
    /// How long that is believed against the read: somebody may have opened the task again.
    private static let believedFor: TimeInterval = 120

    /// The project's tasks with those closes in them.
    func graph() -> GraphSnapshot? {
        guard var graph = inputs.graph(project) else { return nil }
        justClosed = justClosed.filter { task, at in
            now.timeIntervalSince(at) < Self.believedFor && graph.beads[task].map { !IntakeDisplayStatus.isClosed($0.status) } ?? false
        }
        for task in justClosed.keys { graph.beads[task]?.status = "closed" }
        return graph
    }

    /// The closed waves of an intake that are not on main yet.
    func unlanded(_ intake: UUID) -> Set<Int>? {
        _ = graph()
        return inputs.closedWaves(intake, Set(justClosed.keys))?.subtracting(book.landed(intake))
    }

    init(project: String, book: LandingBook, service: LandingService) {
        self.project = project; self.book = book; self.service = service
        saved = book
    }

    /// Branch → why its finished work does not land, for a lane with no landing (`lookAtResting`).
    var resting: [String: WireLanding] = [:]
    private var shown: [String: WireLanding] = [:]

    // MARK: Running

    private var passing: Task<Void, Never>?
    private var again = false
    private var side: [UUID: Task<Void, Never>] = [:]
    /// Those who wait for the landing worktree.
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isTaken = false

    var isBusy: Bool { passing != nil || !side.isEmpty }

    /// Starts a pass, or has the one under way look again at its end.
    func kick() {
        if passing != nil { again = true; return }
        passing = Task { [weak self] in
            while let self {
                again = false
                await alone { await self.step() }
                guard again else { break }
            }
            self?.passing = nil
        }
    }

    func settlePass() async { while let running = passing { await running.value } }

    func settle() async {
        while true {
            if let running = passing { await running.value } else if let next = side.values.first { await next.value } else { return }
        }
    }

    /// For what can take minutes and must hold up nothing here.
    func aside(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        side[id] = Task { [weak self] in
            await work()
            self?.side[id] = nil
        }
    }

    /// One at a time: the landing worktree is one folder.
    func alone<T>(_ work: () async -> T) async -> T {
        if isTaken { await withCheckedContinuation { waiting.append($0) } } else { isTaken = true }
        defer { if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() } }
        return await work()
    }

    // MARK: The runs

    func run(_ id: UUID) -> LandingRun? { book.runs.first { $0.id == id } }
    var oldestFirst: [LandingRun] { book.runs.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) } }

    /// The landing of a swarm's branch. By the branch: a swarm that is started again has another id.
    func run(for record: SwarmRecord) -> LandingRun? {
        record.laneRef.flatMap { lane in book.runs.first { $0.branch == lane.branch } }
    }

    func isLanding(_ record: SwarmRecord) -> Bool {
        updating.contains(record.laneRef?.branch ?? "") || run(for: record).map { $0.stage != .halted } ?? false
    }

    /// `run` as it is now, if it is still at the step it was at then.
    func current(_ run: LandingRun) -> LandingRun? {
        guard let now = self.run(run.id), now.stage == run.stage, now.source == run.source, now.mainTip == run.mainTip, now.merge == run.merge,
              service.isOn(project) else { return nil }
        return now
    }

    /// The only way a run changes its stage.
    func apply(_ event: LandingEvent, to id: UUID) {
        guard let i = book.runs.firstIndex(where: { $0.id == id }) else { return }
        let before = book.runs[i], after = LandingPolicy.next(before, event, at: now)
        guard after != before else { return }
        book.runs[i] = after
        var notes = book[notes: id]
        if after.stage != before.stage || after.merge != before.merge { (notes.wait, notes.failures) = (nil, 0) }
        if after.gates.isEmpty { (notes.judged, notes.cutOff) = (0, 0) }
        if after.waitingSince == nil { (notes.told, notes.letGo) = ([], false) }
        if after.stage != .halted { notes.goesOnWith = nil }
        book[notes: id] = notes
        if after.question != before.question { asked[id] = nil }
        if after.stage == .landed { return finish(after) }
        if after.stage == .halted, before.stage != .halted { log(.error, "Landing stopped: " + (after.reason ?? ""), after) }
        tellPerson(id)
        outside()
        commit()
    }

    func fail(_ run: LandingRun, _ reason: String, until cause: LandingNotes.Cause? = nil, quietly: Bool = false) {
        // Before the event: what the person asked for needs no notification.
        if quietly { book[notes: run.id].alerted = .halted }
        apply(.failed(LandingText.plain(reason, places: places(run))), to: run.id)
        guard self.run(run.id)?.stage == .halted else { return }
        book[notes: run.id].goesOnWith = cause
        commit()
    }

    /// Git, or the start of a test, did not work. It may the next time, so it is tried twice more. Always
    /// false: the next pass does that.
    func stumble(_ run: LandingRun, _ why: String) -> Bool {
        book[notes: run.id].failures += 1
        if book[notes: run.id].failures > 2 { fail(run, why) }
        return false
    }

    func waits(_ run: LandingRun, for what: LandingWait.What?) {
        guard self.run(run.id) != nil else { return }
        var notes = book[notes: run.id]
        if let what {
            if notes.wait?.isSame(as: what) == true { notes.wait?.what = what } else { notes.wait = LandingWait(what, since: now) }
        } else {
            notes.wait = nil
        }
        book[notes: run.id] = notes
    }

    /// The branch is on main.
    func finish(_ run: LandingRun) {
        book.landed[run.intake.uuidString, default: []].formUnion(run.waves)
        book.behind.insert(run.branch)
        if run.stage == .landed || run.holdsClaims { updating.insert(run.branch) }
        book.runs.removeAll { $0.id == run.id }
        book.notes[run.id.uuidString] = nil
        asked[run.id] = nil
        log(.lane, (run.wave.map { "wave \($0) of " } ?? "") + "\(run.branch) is on main", run)
        outside()
        commit()
    }

    /// Takes a landing back, as if it had never begun.
    func drop(_ run: LandingRun) {
        book.runs.removeAll { $0.id == run.id }
        book.notes[run.id.uuidString] = nil
        asked[run.id] = nil
    }

    func log(_ kind: SwarmLogEntry.Kind, _ text: String, _ run: LandingRun) {
        swarms?.store.append(SwarmLogEntry(at: now, kind: kind, detail: text), swarm: run.swarm)
    }

    /// The paths in a reason that have a name a person knows.
    func places(_ run: LandingRun) -> [String: String] {
        var places = [landing: "the landing folder", run.worktree: "its folder", project: "the main checkout"]
        for (path, name) in places { if let real = CheckoutPath.real(path) { places[real] = name } }
        return places
    }

    /// Saves and draws again what changed.
    func commit() {
        guard book != saved || resting != shown else { return }
        shown = resting
        if book != saved { service.save(book, project: project) }
        saved = book
        swarms?.landingChanged()
    }

    // MARK: What must be true outside

    private static let testStages: Set<LandingStage> = [.testing, .retesting, .testingMain]
    /// The shared stack is given back once no test can use it: one that was ended still does for a moment.
    var needsStack: Bool { !book.tests.isEmpty || book.runs.contains { Self.testStages.contains($0.stage) } }
    private var mayHaveStack = true

    /// Makes the holds, the locks and the tests fit the runs, whatever was there: it is also what puts right
    /// what a crash, a Turn Off or a stopped swarm left.
    func outside() {
        guard let swarms else { return }
        for record in swarms.liveRecords(forProject: project) {
            guard let lane = record.laneRef else { continue }
            let run = run(for: record)
            if let run, run.holdsClaims {
                swarms.setHold(SwarmHold(kind: .landing, reason: LandingText.hold(run)), swarm: record.id)
            } else if !updating.contains(lane.branch), record.hold?.kind == .landing, record.hold != .lastWave {
                swarms.setHold(nil, swarm: record.id)
            }
        }
        for hold in locks.holds(project: project) ?? [] where !holdsFiles(hold.run) { locks.endHold(run: hold.run, project: project) }

        var needed = Set(book.runs.compactMap(awaited))
        if let setup = book.folder?.setup { needed.insert(setup) }
        for test in book.tests where !needed.contains(test) { gates.cancel(test) }
        if needsStack {
            mayHaveStack = true
        } else if mayHaveStack {
            mayHaveStack = false
            locks.releaseAll(session: book.holder, reason: "the tests of a landing ended")
        }
    }

    private func holdsFiles(_ id: UUID) -> Bool { run(id)?.waitingSince != nil && !book[notes: id].letGo }

    /// Tells the person once that a landing needs them.
    private func tellPerson(_ id: UUID) {
        guard let run = run(id) else { return }
        guard run.needsYou else { book[notes: id].alerted = nil; return }
        guard book[notes: id].alerted != run.stage else { return }
        book[notes: id].alerted = run.stage
        let text = LandingText.alert(run)
        inputs.alert(id, project, text.title, text.body)
    }

    /// And of a wait that nothing else would ever end.
    func alarms() {
        for run in book.runs {
            guard let wait = book[notes: run.id].wait, wait.hasAlarm, !wait.told, now.timeIntervalSince(wait.since) >= LandingWait.long else { continue }
            book[notes: run.id].wait?.told = true
            let text = LandingText.alert(run, waiting: wait.what)
            inputs.alert(run.id, project, text.title, text.body)
        }
    }

    // MARK: What the screens show

    func wire(_ run: LandingRun) -> WireLanding {
        let wait = book[notes: run.id].wait
        return WireLanding(stage: run.stage.rawValue, line: LandingText.line(run, waiting: wait?.what), wave: run.wave,
                           since: wait?.since ?? run.since, needsYou: run.needsYou || wait?.told == true)
    }

    func log(_ intake: UUID) -> URL? { book.logs[intake.uuidString].map(gates.log) }
}

extension LandingRun {
    /// Whether it uses the landing worktree, so that no other run may.
    var needsFolder: Bool {
        switch stage {
        case .merging, .conflict, .testing, .retesting, .testingMain, .triage, .waitingForMain: true
        case .draining, .queued, .fixing, .landed, .halted: false
        }
    }
}
