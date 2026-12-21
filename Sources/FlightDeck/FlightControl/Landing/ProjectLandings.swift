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
    /// Branch → the files in which main and the branch did not merge, until main comes in.
    var conflictFiles: [String: [String]] = [:]
    /// Branch → what each stopped agent was told about why main did not come in, so that each cause is told once.
    var toldStopped: [String: Set<String>] = [:]
    /// What the log of a test run said, by run and pattern.
    var readings: [String: GateResult] = [:]
    /// Lane and main → whether the lane has commits that main lacks.
    var aheadOf: [String: Bool] = [:]
    /// What the app before left is being put right, or was.
    var launching: Task<Void, Never>?
    /// The branches as this pass read them.
    var refsNow: Refs?
    /// Tasks that an agent closed, and when. The read of all tasks that the waves come from can be older.
    var justClosed: [String: Date] = [:]
    /// Task → its intake, read once in each pass: it is made from all the project's tasks.
    var ownersNow: [String: UUID]?
    var owners: [String: UUID] {
        if let ownersNow { return ownersNow }
        let owners = inputs.owners(project)
        ownersNow = owners
        return owners
    }
    /// "<commit> <tip>" → whether that tip has it.
    var contained: [String: Bool] = [:]
    /// The test runs that this app started, and has watched since.
    var watched: Set<UUID> = []
    /// Test run → the tab that was seen at work in its folder.
    var users: [UUID: String] = [:]
    /// No git of an app that quit works in the landing folder any more.
    var hasNoOrphan = false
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

    /// The closed waves of an intake that are not on main yet, each with its tasks. Nil when not known.
    func unlanded(_ intake: UUID) -> [Int: Set<String>]? {
        _ = graph()
        let landed = book.landed(intake)
        return inputs.closedWaves(intake, project, Set(justClosed.keys))?.filter { !landed.contains($0.key) }
    }

    /// Which settings the landing of a branch goes by: the one place that says so.
    func readiness(of branch: String) -> LaneReadiness { inputs.settings(project) }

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
        // With the service, which this only has unowned: the app can be quitting.
        passing = Task { [weak self, service] in
            defer { withExtendedLifetime(service) {} }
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
        side[id] = Task { [weak self, service] in
            defer { withExtendedLifetime(service) {} }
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
        if after.waitingSince == nil {
            (notes.told, notes.letGo, notes.waited) = ([], false, 0)
            clocks[id]?.main = 0
        }
        if after.stage != .halted { notes.goesOnWith = nil }
        if after.stage == .draining { notes.left = [] }
        if !Self.testStages.contains(after.stage) || after.gates.isEmpty { notes.again = nil }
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
        if quietly { book[notes: run.id].alerted.insert(LandingStage.halted.rawValue) }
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
            if notes.wait?.isSame(as: what) == true { notes.wait?.what = what } else {
                notes.wait = LandingWait(what, since: now)
                clocks[run.id]?.wait = 0
            }
        } else {
            notes.wait = nil
        }
        book[notes: run.id] = notes
    }

    /// The branch is on main. Its hold stays until main is in it, if it is quiet (`updateLanes`).
    func finish(_ run: LandingRun) {
        book.landed[run.intake.uuidString, default: []].formUnion(run.waves)
        book.behind.insert(run.branch)
        updating.insert(run.branch)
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

    // MARK: Time

    private var lastCount: Date?
    /// Run → how long it has waited for main, and how long its present wait goes on. In memory: saving each
    /// step would write the file at every pass.
    private var clocks: [UUID: (main: TimeInterval, wait: TimeInterval)] = [:]
    private static let savedEvery: TimeInterval = 5 * 60

    /// Since the last pass, but never more than a step: a Mac that slept, or an app that was closed, gave
    /// nobody the chance to do anything.
    func countTime() -> TimeInterval {
        let step = lastCount.map { min(service.longestStep, max(0, now.timeIntervalSince($0))) } ?? 0
        lastCount = now
        for run in book.runs {
            var clock = clocks[run.id] ?? (book[notes: run.id].waited, 0)
            // One that waits for the turn holds no files and asks nobody.
            if run.waitingSince != nil, run.needsYou || run.id == book.turn {
                clock.main += step
                if clock.main - book[notes: run.id].waited >= Self.savedEvery { book[notes: run.id].waited = clock.main }
            }
            if book[notes: run.id].wait != nil { clock.wait += step }
            clocks[run.id] = clock
        }
        clocks = clocks.filter { run($0.key) != nil }
        return step
    }

    func waited(_ id: UUID) -> TimeInterval { clocks[id]?.main ?? book[notes: id].waited }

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
        // Main's test is of use once it was seen to end, and only to a landing that still waits for it.
        let awaited = Set(book.runs.compactMap(awaited))
        let tests = book.mainTests.filter { $0.isChecked == true || awaited.contains($0.run) }
        if tests != book.mainTests { book.mainTests = tests }
        for hold in locks.holds(project: project) ?? [] where !holdsFiles(hold.run) { locks.endHold(run: hold.run, project: project) }

        var needed = awaited
        if let setup = book.folder?.setup {
            if service.isOn(project), book.runs.contains(where: { $0.stage == .merging }) {
                needed.insert(setup)
            } else if gates.state(setup) == .running {
                // Nobody waits for it, and it can take hours. The next landing makes the folder again.
                book.folder = nil
            }
        }
        for test in book.tests where !needed.contains(test) { gates.cancel(test) }
        if needsStack {
            mayHaveStack = true
        } else if mayHaveStack {
            mayHaveStack = false
            locks.releaseAll(session: book.holder, reason: "the tests of a landing ended")
        }
    }

    /// Not while another landing has the turn: nothing would end that hold but the other's tests.
    private func holdsFiles(_ id: UUID) -> Bool {
        guard let run = run(id), run.waitingSince != nil, !book[notes: id].letGo else { return false }
        return run.needsYou || book.turn == id
    }

    /// Tells the person that a landing needs them: once for each thing, until it needs nobody again.
    func tellPerson(_ id: UUID) {
        guard let run = run(id) else { return }
        guard run.needsYou else { (book[notes: id].alerted, book[notes: id].asks) = ([], nil); return }
        let what = run.stage == .halted ? run.stage.rawValue : book[notes: id].asks?.rawValue ?? run.stage.rawValue
        guard book[notes: id].alerted.insert(what).inserted else { return }
        let text = LandingText.alert(run)
        inputs.alert(id, project, text.title, text.body)
    }

    /// And of a wait that nothing else would ever end.
    func alarms() {
        for run in book.runs {
            guard let wait = book[notes: run.id].wait, wait.hasAlarm, !wait.told, (clocks[run.id]?.wait ?? 0) >= LandingWait.long else { continue }
            book[notes: run.id].wait?.told = true
            let text = LandingText.alert(run, waiting: wait.what)
            inputs.alert(run.id, project, text.title, text.body)
        }
    }

    /// How long the Integrator's agent may go on in the landing folder with no question open.
    static let integratorMayGoOn: TimeInterval = 10 * 60
    private var lingering: TimeInterval = 0
    private var isLingerTold = false

    /// Nothing lands while it does, and only the tab ends it. Also where nothing waits for the folder yet.
    func watchIntegrator(_ step: TimeInterval) {
        guard let worker = service.helper?.atWork(project: project), !book.runs.contains(where: { $0.question != nil }) else {
            (lingering, isLingerTold) = (0, false)
            return
        }
        lingering += step
        guard lingering >= Self.integratorMayGoOn else { return }
        for run in book.runs where book[notes: run.id].wait?.isSame(as: .integrator("")) == true { book[notes: run.id].wait?.told = true }
        guard !isLingerTold else { return }
        isLingerTold = true
        let text = LandingText.integratorGoesOn(worker.name)
        // By the tab's own id, so that a click opens it.
        inputs.alert(worker.session, project, text.title, text.body)
    }

    // MARK: What the screens show

    func wire(_ run: LandingRun) -> WireLanding {
        let wait = book[notes: run.id].wait
        return WireLanding(stage: run.stage.rawValue, line: LandingText.line(run, waiting: wait?.what, left: book[notes: run.id].left, again: book[notes: run.id].again), wave: run.wave,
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
