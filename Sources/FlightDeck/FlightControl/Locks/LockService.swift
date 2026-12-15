import FleetKit
import Foundation
import IntakeKit
import OSLog

enum LockTiming {
    /// How often a project that holds locks is checked against git.
    static let sweep: TimeInterval = 20
    /// How long a refusal may wait on git. The edit hook itself gives up at 2 s.
    static let check: TimeInterval = 1
    /// A waiter that stops polling is forgotten.
    static let waiter: TimeInterval = 10
    /// Counted seconds a tab may be gone before its locks go.
    static let goneTab: TimeInterval = 120
    /// Counted seconds a tab that holds no task may be not working before its locks go.
    static let idle: TimeInterval = 3600
    /// The most one step between two sweeps counts, so a sleeping Mac expires nobody.
    static let step: TimeInterval = 60
    /// One read of a task's state per this long.
    static let taskRead: TimeInterval = 60
    /// How long that read may take; after it, the state could not be read.
    static let taskPatience: TimeInterval = 5
    /// A project whose checkout could not be read is not read again for this long.
    static let checkoutRetry: TimeInterval = 20
    static let save: TimeInterval = 1
}

/// The only writer of the lock tables. It answers the `flightdeck lock` verbs and the agents' hooks
/// from memory, and frees a lock once git shows its file committed (`LockTable.settle`'s 120 s rule).
///
/// Only a **managed** caller, a tab that holds a swarm's task, takes edit locks or is refused. An agent of
/// a live swarm that has no task, or has none any more, is managed with no task: refused as before, but
/// it takes none.
///
/// Re-entrancy: git and the task store are asked with an `await`, and any other request can run in
/// it. So nothing read before an `await` is acted on after it. A caller's standing, the table and
/// the blockers are read again, and an answer about a lock applies only while that lock is the very
/// one it was asked about (`Stamp`): not edited again, taken by another, or moved meanwhile.
@MainActor
final class LockService {
    struct Managed: Equatable { var holder: LockHolder; var project: String }

    struct Inputs {
        /// Session → its claim; nil = unmanaged. A holder with no task can only be refused.
        var managed: (UUID) -> Managed?
        var tab: (UUID) -> (name: String, project: String)?
        var working: (UUID) -> Bool
        var isEnabled: (String) -> Bool
        /// (task, project); nil = could not read.
        var taskClosed: (String, String) async -> Bool?
        var denied: (UUID, GuardBlock) -> Void
    }

    private enum Status { static let ok = "ok", held = "held", deadlock = "deadlock", unmanaged = "unmanaged" }
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "locks")
    private static let unmanaged = WireLockReply(status: Status.unmanaged)
    private static let ok = WireLockReply(status: Status.ok)
    private static let noTask = WireLockReply(status: Status.unmanaged, text: LockText.noTask)

    /// Project; a lock was added, moved or freed (not a repeat edit).
    var onChange: ((String) -> Void)?
    /// Where log lines go; a test reads them.
    var log: (String) -> Void = { line in LockService.logger.notice("\(line, privacy: .public)") }

    /// The projects where an agent of a live swarm holds a task. Set on every change of a swarm.
    var liveProjects: Set<String> = [] {
        didSet { saveLive() }
    }
    /// The checkouts of those that were last written for the commit check (`LiveCheckouts`).
    private var savedLive: Set<String>?

    private let inputs: Inputs
    private let store: LockStore
    private let git: CheckoutGit
    private let now: () -> Date

    /// Project key → its table. Empty until this instance is the writer.
    private var tables: [String: LockTable] = [:]
    private var loaded = false
    private var writerTriedAt: Date?
    /// What the app asked for before this instance was the writer, done when it is.
    private var pending: [(LockService) -> Void] = []
    private var waits = LockWaits()
    /// Session → the file it was last refused, or last polled for, and the one it was last refused a
    /// commit of (see `waiters`).
    private var refusals: [UUID: [Refusal]] = [:]
    private struct Refusal { var project: String, file: String, task: String?, at: Date, byCommit: Bool }

    private struct Checkout { var root: String; var exempt: [String]; var ignoresCase: Bool }
    private var checkouts: [String: Checkout] = [:]
    private var checkoutReads: [String: Task<Void, Never>] = [:]
    private var checkoutFailedAt: [String: Date] = [:]

    private var lastSweep: Date?
    /// Project → its sweep under way. One each, so that a project whose reads hang holds up no other.
    private var sweeps: [String: Task<Void, Never>] = [:]
    /// How many times git has been asked, and project → path → the latest of those applied to it.
    private var readings = 0
    private var applied: [String: [String: Int]] = [:]
    /// Session → counted seconds its tab has been gone, or has held no task and not been working.
    private var gone: [UUID: TimeInterval] = [:]
    private var idle: [UUID: TimeInterval] = [:]
    /// `"<project>|<task>"` → when its state was last read.
    private var taskReadAt: [String: Date] = [:]
    /// The reads that have not come back, which may be long after they were given up on.
    private var taskReads: Set<String> = []

    private var unsaved: Set<String> = []
    private var savedAt: [String: Date] = [:]

    init(inputs: Inputs, store: LockStore, git: CheckoutGit, clock: WatchClock?, now: @escaping () -> Date = Date.init) {
        self.inputs = inputs; self.store = store; self.git = git; self.now = now
        _ = isWriter()
        clock?.add(self) { [weak self] in self?.clockTick() }
    }

    // MARK: Requests

    func handle(_ request: WireLockRequest, caller: ControlCaller) async -> WireLockReply {
        guard isWriter() else { return Self.unmanaged }
        switch request.op {
        case WireLockRequest.Op.edit: return await edit(request, caller)
        case WireLockRequest.Op.check: return await check(request, caller)
        case WireLockRequest.Op.wait: return await wait(request, caller)
        case WireLockRequest.Op.add: return await add(request, caller)
        case WireLockRequest.Op.release: return release(request, caller)
        case WireLockRequest.Op.list: return list(request, caller)
        case WireLockRequest.Op.why: return why(request, caller)
        default: return WireLockReply(status: Status.unmanaged, text: "Flight Deck does not know lock \(LockText.shown(request.op)).")
        }
    }

    /// The pre-edit hook. A free file is taken with no suspension at all.
    private func edit(_ request: WireLockRequest, _ caller: ControlCaller) async -> WireLockReply {
        var check = Recheck()
        while true {
            guard let me = standing(caller) else { return Self.unmanaged }
            let files = resources(request.paths, in: me.project, me.checkout)
            switch takeForTask(files, by: me.holder, in: me.project) {
            case .granted:
                // A file that is never locked says nothing about what it was refused.
                if !files.isEmpty { refusals[me.holder.session] = nil }
                return Self.ok
            case .held(let blockers):
                if await freedByACommit(blockers, in: me.project, me.checkout, &check) { continue }
                let first = blockers[0], text = denial(first)
                let file = refuse(me, files, by: first, text)
                log("denied \(LockText.shownName(me.holder.agentName)) an edit of \(LockText.shown(file)): held by \(LockText.shownName(first.holder.agentName))")
                return WireLockReply(status: Status.held, text: text, locks: wire(blockers, me.project))
            case .landing(let hold): return stopped(by: hold, files, me)
            }
        }
    }

    /// No agent is in the way, so none is named and nobody is marked as blocked by one.
    private func stopped(by hold: LandingHold, _ files: [String], _ me: Standing) -> WireLockReply {
        // A file that another landing stops would be named with the wrong branch.
        let path = files.first { table(me.project).landing(blocking: [$0], by: me.holder)?.run == hold.run } ?? ""
        return WireLockReply(status: Status.held, text: LockText.landing(hold, path: path))
    }

    /// The pre-commit guard: takes no lock, and refuses only a managed caller.
    private func check(_ request: WireLockRequest, _ caller: ControlCaller) async -> WireLockReply {
        guard let session = Self.session(caller), inputs.managed(session) != nil else {
            logHandRunCommit(request, caller)
            return Self.ok
        }
        var check = Recheck()
        while true {
            guard let me = standing(caller) else { return Self.unmanaged }
            if let checkout = request.checkout, CheckoutPath.real(checkout) != me.checkout.root { return Self.ok }
            let files = staged(request.paths, in: me.project, me.checkout)
            let blockers = table(me.project).blocking(files, mode: .exclusive, by: me.holder)
            if blockers.isEmpty {
                // A refused commit held a file by mistake (`git add -A`) unless an edit of it was refused too.
                keepRefusals(of: session) { !$0.byCommit && !($0.project == me.project && files.contains($0.file)) }
                return Self.ok
            }
            if await freedByACommit(blockers, in: me.project, me.checkout, &check) { continue }
            let text = LockText.refusedCommit(blockers, isOpen: isOpen)
            refuse(me, files, by: blockers[0], text, byCommit: true)
            log("refused \(LockText.shownName(me.holder.agentName)) a commit of \(Self.names(blockers))")
            return WireLockReply(status: Status.held, text: text, locks: wire(blockers, me.project))
        }
    }

    private func logHandRunCommit(_ request: WireLockRequest, _ caller: ControlCaller) {
        guard let root = request.checkout.flatMap(CheckoutPath.real) else { return }
        let nobody = Self.nobody(Self.session(caller) ?? UUID())
        for (project, checkout) in checkouts where checkout.root == root && inputs.isEnabled(project) {
            let held = table(project).blocking(staged(request.paths, in: project, checkout), mode: .exclusive, by: nobody)
            guard !held.isEmpty else { continue }
            let who = Self.session(caller).flatMap { inputs.tab($0)?.name } ?? "a shell"
            log("allowed \(LockText.shownName(who)), not managed, a commit of \(Self.names(held))")
        }
    }

    /// One poll of `lock wait`. A glob is only waited for, never taken: a refusal names the holder's
    /// own pattern, and taking that would lock the whole of it for as long as the task lasts.
    private func wait(_ request: WireLockRequest, _ caller: ControlCaller) async -> WireLockReply {
        var check = Recheck()
        while true {
            guard let me = standing(caller) else { return Self.unmanaged }
            guard me.holder.task != nil else { return Self.noTask }
            let session = me.holder.session
            let wanted = resources(request.paths, in: me.project, me.checkout, tokens: true)
            var blockers = table(me.project).blocking(wanted, mode: .exclusive, by: me.holder)
            if blockers.isEmpty {
                let plain = wanted.filter { !$0.contains("*") && !$0.contains("?") }
                switch take(plain, mode: .exclusive, by: me.holder, byHand: false, in: me.project) {
                case .granted(let taken):
                    waits.clear(session)
                    refusals[session] = nil
                    return WireLockReply(status: Status.ok, locks: wire(taken, me.project))
                case .held(let others): blockers = others
                case .landing(let hold): return stopped(by: hold, plain, me)
                }
            }
            if await freedByACommit(blockers, in: me.project, me.checkout, &check) { continue }
            if let mine = waits.deadlock(caller: me.holder, on: wanted, table: table(me.project), now: now()) {
                waits.clear(session)
                return WireLockReply(status: Status.deadlock, text: LockText.deadlock(mine, with: blockers[0].holder.agentName),
                                     locks: wire(mine, me.project))
            }
            waits.wait(me.holder, on: wanted, until: now() + LockTiming.waiter)
            let text = denial(blockers[0])
            refuse(me, wanted, by: blockers[0], text)
            return WireLockReply(status: Status.held, text: text, locks: wire(blockers, me.project))
        }
    }

    /// Notes that `me` is refused one of `files`, which `blocker` holds, and tells the app. Returns which.
    @discardableResult
    private func refuse(_ me: Standing, _ files: [String], by blocker: LockEntry, _ text: String, byCommit: Bool = false) -> String {
        let file = files.first { table(me.project).blocking([$0], mode: .exclusive, by: me.holder).contains(blocker) } ?? blocker.resource
        keepRefusals(of: me.holder.session) { $0.byCommit != byCommit }
        refusals[me.holder.session, default: []].append(Refusal(project: me.project, file: file, task: me.holder.task, at: now(), byCommit: byCommit))
        inputs.denied(me.holder.session, GuardBlock(file: file, pattern: blocker.resource, holder: blocker.holder.agentName,
                                                    message: text.components(separatedBy: "\n")[0]))
        return file
    }

    private func keepRefusals(of session: UUID, where keep: (Refusal) -> Bool) {
        let kept = refusals[session]?.filter(keep) ?? []
        refusals[session] = kept.isEmpty ? nil : kept
    }

    private func add(_ request: WireLockRequest, _ caller: ControlCaller) async -> WireLockReply {
        var check = Recheck()
        while true {
            guard let session = Self.session(caller) else {
                return WireLockReply(status: Status.unmanaged, text: "Only a Flight Deck tab can hold a lock.")
            }
            guard let me = standing(caller, orTab: true) else { return Self.unmanaged }
            // A tab with no claim may lock by hand. An agent whose claim is over may not.
            if let claim = inputs.managed(session), claim.holder.task == nil { return Self.noTask }
            let wanted = resources(request.paths, in: me.project, me.checkout, tokens: true)
            switch take(wanted, mode: request.shared == true ? .shared : .exclusive, by: me.holder, byHand: true, in: me.project) {
            case .granted(let taken):
                waits.clear(session)
                if !taken.isEmpty { refusals[session] = nil }
                let text = taken.isEmpty ? "Nothing was locked: these files are never locked, or are not in this project." : nil
                return WireLockReply(status: Status.ok, text: text, locks: wire(taken, me.project))
            case .held(let blockers):
                if await freedByACommit(blockers, in: me.project, me.checkout, &check) { continue }
                return WireLockReply(status: Status.held, text: denial(blockers[0]), locks: wire(blockers, me.project))
            case .landing(let hold): return stopped(by: hold, wanted, me)
            }
        }
    }

    /// A tab frees its own locks, in its own project. A human's shell frees anyone's, in the checkout
    /// the request names, so leaving it out cannot free every project.
    private func release(_ request: WireLockRequest, _ caller: ControlCaller) -> WireLockReply {
        let session = Self.session(caller)
        var projects: [String] = []
        if session != nil {
            guard let own = project(of: caller), checkout(of: own) != nil else { return Self.unmanaged }
            projects = [own]
        } else if caller == .human {
            if let root = request.checkout.flatMap(CheckoutPath.real) {
                projects = tables.keys.sorted().filter { checkout(of: $0)?.root == root }
            }
            guard !projects.isEmpty else {
                return WireLockReply(status: Status.unmanaged, text: "Run this in the project whose locks you want to release.")
            }
        } else {
            return Self.unmanaged
        }
        var freed: [WireLock] = [], refused: [LockEntry] = [], refusedWire: [WireLock] = []
        for project in projects {
            guard let checkout = checkout(of: project) else { continue }
            let wanted = resources(request.paths, in: project, checkout, tokens: true)
            let named = table(project).entries.filter {
                request.all == true ? session == nil || $0.holder.session == session : wanted.contains($0.resource)
            }
            let mine = named.filter { session == nil || $0.holder.session == session }
            let theirs = named.filter { e in !mine.contains { $0.resource == e.resource } }
            refused += theirs
            refusedWire += wire(theirs, project)
            guard !mine.isEmpty else { continue }
            drop(mine, from: project)
            freed += wire(mine, project)
            log("released \(Self.names(mine)) by hand")
        }
        if let first = refused.first {
            return WireLockReply(status: Status.held, text: denial(first), locks: refusedWire)
        }
        return WireLockReply(status: Status.ok, locks: freed)
    }

    /// The project a path names; else the caller's own; else every project.
    private func list(_ request: WireLockRequest, _ caller: ControlCaller) -> WireLockReply {
        var projects = tables.keys.sorted()
        if !request.paths.isEmpty {
            projects = projects.filter { project in
                request.paths.contains { path in
                    if Self.key(path) == project { return true }
                    guard let root = checkout(of: project)?.root else { return false }
                    return CheckoutPath.real(path) == root || CheckoutPath.relative(path, to: root) != nil
                }
            }
        } else if request.all != true, let own = project(of: caller) {
            projects = projects.filter { $0 == own }
        }
        return WireLockReply(status: Status.ok, locks: projects.flatMap { wire(table($0).entries, $0) })
    }

    /// Every lock on the named paths, the caller's own included. `held` when there is one. A tab asks
    /// about its own project; a shell about the project a path is in, or the checkout it names.
    private func why(_ request: WireLockRequest, _ caller: ControlCaller) -> WireLockReply {
        let own = project(of: caller)
        if let own, checkout(of: own) == nil { return Self.unmanaged }
        let root = request.checkout.flatMap(CheckoutPath.real)
        let projects = own.map { [$0] } ?? checkouts.keys.sorted().filter { root == nil || checkouts[$0]?.root == root }
        var lines: [String] = [], locks: [WireLock] = []
        for path in request.paths {
            for project in projects {
                guard let checkout = checkouts[project],
                      let resource = resource(path, in: project, checkout, tokens: own != nil || root != nil) else { continue }
                if isExempt(resource, checkout) { lines.append("\(LockText.shown(resource)) is never locked."); break }
                let held = table(project).blocking([resource], mode: .exclusive, by: Self.nobody(UUID()))
                lines += held.isEmpty ? ["Nobody is editing \(LockText.shown(resource))."] : held.map { LockText.editing($0) + "." }
                locks += wire(held, project)
                break
            }
        }
        return WireLockReply(status: locks.isEmpty ? Status.ok : Status.held,
                             text: lines.isEmpty ? nil : lines.joined(separator: "\n"), locks: locks)
    }

    // MARK: The rest of the app

    /// Whether this instance has the locks. In an app swap the old one has them until it is gone.
    var isReady: Bool { isWriter() }

    func held(project: String) -> [HeldReservation] {
        guard isWriter() else { return [] }
        let key = Self.key(project), waiters = waiters(in: key)
        return table(key).entries.map {
            HeldReservation(pattern: $0.resource, holder: $0.holder.agentName, since: $0.since,
                            waiters: waiters.isEmpty ? [] : waiters[Stamp($0)]?.sorted() ?? [])
        }
    }

    /// Whether an agent waits for one of the project's locks. Nothing to do when none was refused.
    func hasWaiters(project: String) -> Bool { !refusals.isEmpty && !waiters(in: Self.key(project)).isEmpty }

    /// The locks agents wait for, with their names. One that was refused an edit or polls in `lock wait`
    /// waits until the lock that stopped it goes or is taken anew, it takes a file (that one, or another:
    /// it moved on), it may commit it, its task changes, or ten minutes pass with no new try. One refused
    /// a commit, until any of those or any commit it may make.
    private func waiters(in project: String) -> [Stamp: Set<String>] {
        let at = now(), table = table(project)
        var waiters: [Stamp: Set<String>] = [:]
        for session in refusals.keys {
            keepRefusals(of: session) { refusal in
                guard refusal.project == project else { return true }
                guard at.timeIntervalSince(refusal.at) <= ContestedRelation.recentWindow, let claim = inputs.managed(session),
                      claim.holder.task == refusal.task, Self.key(claim.project) == project else { return false }
                let locks = table.blocking([refusal.file], mode: .exclusive, by: claim.holder).filter { $0.since <= refusal.at }
                for lock in locks { waiters[Stamp(lock), default: []].insert(claim.holder.agentName) }
                return !locks.isEmpty
            }
        }
        return waiters
    }

    /// The files `session` holds, tokens such as `stack:db` left out.
    func paths(heldBy session: UUID) -> [String] {
        guard isWriter() else { return [] }
        return tables.values.flatMap(\.entries).filter { $0.holder.session == session && !Self.isToken($0.resource) }
            .map(\.resource).sorted()
    }

    /// Whether `session` has a `lock wait` polling.
    func isWaiting(_ session: UUID) -> Bool { waits.isWaiting(session, now: now()) }

    func releaseAll(session: UUID, reason: String) {
        waits.clear(session)
        refusals[session] = nil
        asWriter { $0.free(reason, before: $1) { _, entry in entry.holder.session == session } }
    }

    func releaseAll(task: String, project: String, reason: String) {
        let key = Self.key(project)
        asWriter { $0.free(reason, before: $1) { project, entry in project == key && entry.holder.task == task } }
    }

    @discardableResult
    func releaseAll(project: String) -> Int {
        let key = Self.key(project)
        saveLive()
        return asWriter { $0.free("Flight Control was turned off", before: $1) { project, _ in project == key } }
    }

    func carry(from old: UUID, to holder: LockHolder) {
        waits.clear(old)
        refusals[old] = nil
        asWriter { service, _ in
            for project in service.tables.keys.sorted() { _ = service.change(project) { $0.carry(from: old, to: holder) } }
            return 0
        }
    }

    /// Does it now, or, before this instance is the writer, once it is: then only to the locks as old as
    /// the call (the date handed over), because the writer before it went on granting them.
    @discardableResult
    private func asWriter(_ act: @escaping (LockService, Date) -> Int) -> Int {
        if isWriter() { return act(self, .distantFuture) }
        let at = now()
        pending.append { _ = act($0, at) }
        return 0
    }

    // MARK: Sweep

    func clockTick() {
        saveDue()
        if lastSweep.map({ abs(now().timeIntervalSince($0)) >= LockTiming.sweep }) ?? true { startSweep() }
    }

    /// Frees what has ended: committed files, closed tabs, closed tasks, a tab left alone.
    func sweep() async {
        startSweep()
        for running in sweeps.values { await running.value }
    }

    private func startSweep() {
        guard isWriter() else { return }
        let at = now()
        let step = min(LockTiming.step, max(0, at.timeIntervalSince(lastSweep ?? at)))
        lastSweep = at
        sweepTabs(step)
        saveLive()
        taskReadAt = taskReadAt.filter { at.timeIntervalSince($0.value) < LockTiming.taskRead }
        for project in tables.keys.sorted() {
            let held = Set(table(project).entries.map(\.resource))
            applied[project] = applied[project]?.filter { held.contains($0.key) }
            guard !held.isEmpty, sweeps[project] == nil else { continue }
            sweeps[project] = Task { [weak self] in
                await self?.sweepCommits(project)
                await self?.sweepClosedTasks(project)
                self?.sweeps[project] = nil
            }
        }
    }

    /// Reads the project's checkout ahead of its first request, which could not wait for it and would
    /// be answered `unmanaged`.
    func prepare(project: String) { _ = checkout(of: Self.key(project)) }

    /// Writes every change not saved yet, now, for an app that is about to quit.
    func saveNow() { saveDue(force: true) }

    /// Waits for the sweeps the clock started and for every checkout being read, then saves.
    func settle() async {
        while let running = sweeps.values.first ?? checkoutReads.values.first { await running.value }
        saveDue(force: true)
    }

    private func sweepTabs(_ step: TimeInterval) {
        let sessions = Set(tables.values.flatMap(\.entries).map(\.holder.session))
        for session in sessions {
            let isGone = inputs.tab(session) == nil
            let isIdle = !isGone && inputs.managed(session)?.holder.task == nil && !inputs.working(session)
            // Counted from the first sweep that saw it, never from before.
            gone[session] = isGone ? gone[session].map { $0 + step } ?? 0 : nil
            idle[session] = isIdle ? idle[session].map { $0 + step } ?? 0 : nil
            if gone[session] ?? 0 >= LockTiming.goneTab { releaseAll(session: session, reason: "its tab closed") }
            // A hand-run tab, or an agent whose claim ended (a stopped swarm, a limit) and nothing released.
            if idle[session] ?? 0 >= LockTiming.idle { releaseAll(session: session, reason: "its tab was left alone") }
        }
        gone = gone.filter { sessions.contains($0.key) }
        idle = idle.filter { sessions.contains($0.key) }
    }

    private func sweepCommits(_ project: String) async {
        guard let checkout = await readCheckout(project) else { return }
        if let exempt = await git.readExemptGlobs(in: checkout.root) { checkouts[project]?.exempt = exempt }
        await settle(table(project).entries, in: project, checkout, within: CheckoutGit.patience)
    }

    private func sweepClosedTasks(_ project: String) async {
        for task in Set(table(project).entries.compactMap(\.holder.task)).sorted() {
            let read = "\(project)|\(task)"
            if let last = taskReadAt[read], abs(now().timeIntervalSince(last)) < LockTiming.taskRead { continue }
            guard !isLive(task, in: project), !taskReads.contains(read) else { continue }
            taskReadAt[read] = now()
            let asked = table(project).entries.filter { $0.holder.task == task }
            // Unreadable: leave the other tasks to the next sweep rather than wait on each in turn.
            guard let closed = await isClosed(task, in: project, as: read) else { return }
            guard closed, !isLive(task, in: project) else { continue }
            let freed = drop(asked, from: project)
            if !freed.isEmpty { log("freed \(Self.names(freed)): task \(task) is closed") }
        }
    }

    /// Nil when it cannot be read in time. The read itself may still be running then.
    private func isClosed(_ task: String, in project: String, as key: String) async -> Bool? {
        let (answers, answer) = AsyncStream.makeStream(of: Bool?.self)
        taskReads.insert(key)
        let read = Task { [weak self, inputs] in
            answer.yield(await inputs.taskClosed(task, project))
            self?.taskReads.remove(key)
        }
        let timer = Task {
            guard (try? await Task.sleep(nanoseconds: UInt64(LockTiming.taskPatience * 1_000_000_000))) != nil else { return }
            read.cancel()
            answer.yield(nil)
        }
        defer { timer.cancel() }
        for await first in answers { return first }
        return nil
    }

    /// Whether a session that holds locks here still has the task in a live swarm.
    private func isLive(_ task: String, in project: String) -> Bool {
        Set(table(project).entries.map(\.holder.session)).contains { session in
            inputs.managed(session).map { $0.holder.task == task && Self.key($0.project) == project } ?? false
        }
    }

    // MARK: Git

    /// What one request has already asked git, and until when it may ask.
    private struct Recheck {
        var asked: Set<Stamp> = []
        let deadline = ContinuousClock.now + .seconds(LockTiming.check)
    }

    /// Before a refusal: asks git about the blockers it has not asked about yet. True when the caller
    /// must look at the table again; false when the blockers are fresh from it and stand.
    private func freedByACommit(_ blockers: [LockEntry], in project: String, _ checkout: Checkout, _ check: inout Recheck) async -> Bool {
        let fresh = blockers.filter { !check.asked.contains(Stamp($0)) }
        let left = ContinuousClock.now.duration(to: check.deadline) / .seconds(1)
        guard !fresh.isEmpty, left > 0 else { return false }
        check.asked.formUnion(fresh.map(Stamp.init))
        await settle(fresh, in: project, checkout, within: left)
        return true
    }

    /// Asks git about `entries`: all at once, then, when that fails, about each path in the time that is
    /// left. One that git cannot read (its Git LFS filter cannot run) must not keep the others locked.
    private func settle(_ entries: [LockEntry], in project: String, _ checkout: Checkout, within seconds: TimeInterval) async {
        let entries = entries.filter { !$0.byHand }
        guard !entries.isEmpty else { return }
        let deadline = ContinuousClock.now + .seconds(seconds)
        if await read(entries, in: project, checkout, within: seconds) { return }
        log("could not read git status in \(LockText.shown(checkout.root))")
        let byPath = Dictionary(grouping: entries, by: \.resource)
        guard byPath.count > 1 else { return }
        for path in byPath.keys.sorted() {
            let left = ContinuousClock.now.duration(to: deadline) / .seconds(1)
            guard left > 0 else { return }
            _ = await read(byPath[path] ?? [], in: project, checkout, within: left)
        }
    }

    /// Asks git about `entries` and applies the answer to those that are still the same lock. Each is
    /// judged as it was when asked about. An answer that comes after a later one was applied to its path
    /// is dropped. When git cannot be read, nothing changes and this is false.
    private func read(_ entries: [LockEntry], in project: String, _ checkout: Checkout, within seconds: TimeInterval) async -> Bool {
        let at = now(), paths = Set(entries.map(\.resource))
        readings += 1
        let reading = readings
        guard let dirty = await git.dirty(paths.sorted(), in: checkout.root, within: seconds) else { return false }
        let current = paths.filter { applied[project]?[$0] ?? 0 < reading }
        for path in current { applied[project, default: [:]][path] = reading }

        // `settle` reads every path it is not told is dirty as clean, so it sees only those asked about.
        var judged = LockTable(entries)
        _ = judged.settle(dirty: dirty, at: at, until: now())
        func byStamp(_ entries: [LockEntry]) -> [Stamp: LockEntry] {
            Dictionary(entries.map { (Stamp($0), $0) }, uniquingKeysWith: { first, _ in first })
        }
        let before = byStamp(entries), after = byStamp(judged.entries)
        let freed = change(project) { table -> [LockEntry] in
            var freed: [LockEntry] = []
            table = LockTable(table.entries.compactMap { entry in
                guard current.contains(entry.resource), let was = before[Stamp(entry)] else { return entry }
                if entry == was {
                    if let kept = after[Stamp(entry)] { return kept }
                    freed.append(entry)
                    return nil
                }
                // Another answer changed it meanwhile. That the file was dirty still counts; that it was clean does not.
                guard dirty.contains(entry.resource) else { return entry }
                var entry = entry
                entry.sawDirty = true
                entry.cleanSince = nil
                return entry
            }, holds: table.holds)
            return freed
        }
        if !freed.isEmpty { log("freed \(Self.names(freed)): committed") }
        return true
    }

    /// The checkout if it is known; else starts reading it and answers nil.
    private func checkout(of project: String) -> Checkout? {
        if let known = checkouts[project] { return known }
        if let failed = checkoutFailedAt[project], abs(now().timeIntervalSince(failed)) < LockTiming.checkoutRetry { return nil }
        if checkoutReads[project] == nil {
            checkoutReads[project] = Task { [weak self, git] in
                let root = await git.topLevel(of: project)
                var exempt: [String] = []
                if let root { exempt = await git.exemptGlobs(in: root) }
                self?.didRead(project, root: root, exempt: exempt)
            }
        }
        return nil
    }

    private func didRead(_ project: String, root: String?, exempt: [String]) {
        checkoutReads[project] = nil
        checkoutFailedAt[project] = root == nil ? now() : nil
        guard let root else { return saveLive() }
        checkouts[project] = Checkout(root: root, exempt: exempt, ignoresCase: CheckoutPath.ignoresCase(root))
        saveLive()
    }

    /// Writes where a swarm is live, if that changed. Of a project that is off, nothing is.
    private func saveLive() {
        guard isWriter() else { return }
        var live: Set<String> = []
        for project in Set(liveProjects.map(Self.key)) where inputs.isEnabled(project) {
            if let checkout = checkout(of: project) { live.insert(checkout.root); continue }
            // What the last run wrote stands until this one knows better.
            if savedLive == nil, checkoutReads[project] != nil { return }
        }
        if live != savedLive, store.saveLive(live) { savedLive = live }
    }

    private func readCheckout(_ project: String) async -> Checkout? {
        if let known = checkout(of: project) { return known }
        await checkoutReads[project]?.value
        return checkouts[project]
    }

    // MARK: Who and what

    private struct Standing { var holder: LockHolder; var project: String; var checkout: Checkout }

    /// The caller's claim and checkout; nil = unmanaged. `orTab` also takes a tab with no claim.
    private func standing(_ caller: ControlCaller, orTab: Bool = false) -> Standing? {
        guard let session = Self.session(caller) else { return nil }
        let holder: LockHolder, project: String
        if let managed = inputs.managed(session) {
            holder = managed.holder
            project = Self.key(managed.project)
        } else if orTab, let tab = inputs.tab(session) {
            holder = LockHolder(session: session, agentName: tab.name, task: nil, lane: "main")
            project = Self.key(tab.project)
        } else {
            return nil
        }
        guard inputs.isEnabled(project), let checkout = checkout(of: project) else { return nil }
        return Standing(holder: holder, project: project, checkout: checkout)
    }

    private func project(of caller: ControlCaller) -> String? {
        Self.session(caller).flatMap { inputs.managed($0)?.project ?? inputs.tab($0)?.project }.map(Self.key)
    }

    /// The lockable resources among absolute `paths`: in the checkout and not exempt.
    private func resources(_ paths: [String], in project: String, _ checkout: Checkout, tokens: Bool = false) -> [String] {
        paths.compactMap { resource($0, in: project, checkout, tokens: tokens) }.filter { !isExempt($0, checkout) }
    }

    private func resource(_ path: String, in project: String, _ checkout: Checkout, tokens: Bool) -> String? {
        if tokens, Self.isToken(path) { return path }
        return CheckoutPath.relative(path, to: checkout.root).map { spelled($0, in: project, checkout) }
    }

    /// The same for paths from git's index, already relative. Links are not followed: a commit of a
    /// link changes the link.
    private func staged(_ paths: [String], in project: String, _ checkout: Checkout) -> [String] {
        paths.map { spelled($0, in: project, checkout) }.filter { !isExempt($0, checkout) }
    }

    /// The table's own spelling of a path that differs from a held one only in case, where case is
    /// ignored: a file that is not on disk yet, or that git's index names another way, has no other.
    private func spelled(_ path: String, in project: String, _ checkout: Checkout) -> String {
        guard checkout.ignoresCase else { return path }
        let lower = path.lowercased()
        return table(project).entries.first { $0.resource.lowercased() == lower }?.resource ?? path
    }

    private func isExempt(_ resource: String, _ checkout: Checkout) -> Bool {
        LockExemptions.isExempt(resource, extra: checkout.exempt) {
            FileManager.default.fileExists(atPath: checkout.root + "/" + $0)
        }
    }

    private func denial(_ entry: LockEntry) -> String { LockText.denied(entry, isOpen: isOpen) }

    private func isOpen(_ session: UUID) -> Bool { inputs.tab(session) != nil }

    private static func key(_ project: String) -> String { FlywheelObserveService.key(project) }

    private static func session(_ caller: ControlCaller) -> UUID? {
        if case .session(let id) = caller { return id }
        return nil
    }

    private static func nobody(_ session: UUID) -> LockHolder {
        LockHolder(session: session, agentName: "", task: nil, lane: "main")
    }

    /// As `LockTable` reads it: a `:` with no `/` before it.
    private static func isToken(_ resource: String) -> Bool {
        resource.firstIndex(of: ":").map { !resource[..<$0].contains("/") } ?? false
    }

    private static func names(_ entries: [LockEntry]) -> String {
        entries.map { "\(LockText.shown($0.resource)) (\(LockText.shownName($0.holder.agentName)))" }.joined(separator: ", ")
    }

    private func wire(_ entries: [LockEntry], _ project: String) -> [WireLock] {
        entries.map {
            WireLock(path: $0.resource, agent: $0.holder.agentName, task: $0.holder.task, session: $0.holder.session,
                     mode: $0.mode.rawValue, since: $0.since, project: project)
        }
    }

    // MARK: The table

    /// One lock as it was when someone looked: an edit, a hand-over or a re-take makes another.
    private struct Stamp: Hashable {
        var resource: String, session: UUID, since: Date, touchedAt: Date
        init(_ entry: LockEntry) {
            resource = entry.resource; session = entry.holder.session; since = entry.since; touchedAt = entry.touchedAt
        }
    }

    /// What a change is judged by: who holds what.
    private struct Holding: Hashable {
        var resource: String, holder: LockHolder, mode: LockMode
        init(_ entry: LockEntry) { resource = entry.resource; holder = entry.holder; mode = entry.mode }
    }

    private func table(_ project: String) -> LockTable { tables[project] ?? LockTable() }

    /// Whether this instance writes the tables: once it does, it always does. Until then it tries once
    /// a sweep period. The first time, it reads what was saved and does what was asked of it meanwhile.
    private func isWriter() -> Bool {
        if loaded { return true }
        let at = now()
        if let tried = writerTriedAt, abs(at.timeIntervalSince(tried)) < LockTiming.sweep { return false }
        writerTriedAt = at
        guard store.isWriter else { return false }
        loaded = true
        tables = store.load()
        for (project, table) in tables where !table.entries.isEmpty { _ = checkout(of: project) }
        let waiting = pending
        pending = []
        for act in waiting { act(self) }
        return true
    }

    private func change<T>(_ project: String, _ body: (inout LockTable) -> T) -> T {
        let before = table(project)
        var after = before
        let result = body(&after)
        guard after != before else { return result }
        tables[project] = after
        unsaved.insert(project)
        saveDue()
        if Set(before.entries.map(Holding.init)) != Set(after.entries.map(Holding.init)) { onChange?(project) }
        return result
    }

    private func take(_ resources: [String], mode: LockMode, by holder: LockHolder, byHand: Bool, in project: String) -> LockOutcome {
        change(project) { $0.take(resources, mode: mode, by: holder, byHand: byHand, at: now()) }
    }

    /// An edit's lock, taken for the caller's task. A caller with none is told what it would be, and takes nothing.
    private func takeForTask(_ resources: [String], by holder: LockHolder, in project: String) -> LockOutcome {
        guard holder.task == nil else { return take(resources, mode: .exclusive, by: holder, byHand: false, in: project) }
        let blockers = table(project).blocking(resources, mode: .exclusive, by: holder)
        return blockers.isEmpty ? .granted([]) : .held(blockers)
    }

    /// Drops those of `entries` that are still the same lock.
    @discardableResult
    private func drop(_ entries: [LockEntry], from project: String) -> [LockEntry] {
        let stamps = Set(entries.map(Stamp.init))
        return change(project) { table in
            let freed = table.entries.filter { stamps.contains(Stamp($0)) }
            table = LockTable(table.entries.filter { !stamps.contains(Stamp($0)) }, holds: table.holds)
            return freed
        }
    }

    @discardableResult
    private func free(_ reason: String, before: Date, _ match: (String, LockEntry) -> Bool) -> Int {
        var count = 0
        for project in tables.keys.sorted() {
            let freed = drop(table(project).entries.filter { $0.touchedAt <= before && match(project, $0) }, from: project)
            if !freed.isEmpty { log("freed \(Self.names(freed)): \(reason)") }
            count += freed.count
        }
        return count
    }

    /// Saves each changed project, at most once a second; the clock comes back for the rest.
    private func saveDue(force: Bool = false) {
        for project in unsaved {
            if !force, let last = savedAt[project], abs(now().timeIntervalSince(last)) < LockTiming.save { continue }
            savedAt[project] = now()
            if store.save(table(project), project: project) { unsaved.remove(project) }
        }
    }
}

/// What a swarm does with its agents' file locks as their claims end or move.
@MainActor
protocol SwarmLocks: AnyObject {
    func releaseAll(session: UUID, reason: String)
    func releaseAll(task: String, project: String, reason: String)
    func paths(heldBy session: UUID) -> [String]
    func carry(from old: UUID, to holder: LockHolder)
}

extension LockService: SwarmLocks {}
