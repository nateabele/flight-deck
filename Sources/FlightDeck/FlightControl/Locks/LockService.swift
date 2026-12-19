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

/// One lane of a project, and the top of the checkout it works in.
struct LaneRoot: Equatable, Hashable {
    /// `LockHolder.mainLane`, or the branch name.
    var lane: String
    var root: String
}

/// The only writer of the lock tables. It answers the `flightdeck lock` verbs and the agents' hooks
/// from memory, and frees a lock once git shows its file committed (`LockTable.settle`'s 120 s rule).
///
/// Only a **managed** caller, a tab that holds a swarm's task, takes edit locks or is refused. An agent of
/// a live swarm that has no task, or has none any more, is managed with no task: refused as before, but
/// it takes none.
///
/// A file's lock is of the **lane** whose checkout the file is in, whoever asks: a path is another file in
/// another checkout, and git is asked there. One request may name files in several.
///
/// Re-entrancy: git and the task store are asked with an `await`, and any other request can run in
/// it. So nothing read before an `await` is acted on after it. A caller's standing, the table and
/// the blockers are read again, and an answer about a lock applies only while that lock is the very
/// one it was asked about (`Stamp`): not edited again, taken by another, or moved meanwhile.
@MainActor
final class LockService {
    struct Managed: Equatable {
        var holder: LockHolder
        var project: String
        /// The top of the holder's own checkout; the project's, unless it is in a branch lane.
        var root: String
        init(holder: LockHolder, project: String, root: String? = nil) {
            self.holder = holder; self.project = project; self.root = root ?? project
        }
    }

    struct Inputs {
        /// Session → its claim; nil = unmanaged. A holder with no task can only be refused.
        var managed: (UUID) -> Managed?
        var tab: (UUID) -> (name: String, project: String)?
        var working: (UUID) -> Bool
        var isEnabled: (String) -> Bool
        /// Project → its live branch lanes. The main lane is implied. Asked on each request, so it must
        /// answer from memory.
        var lanes: (String) -> [LaneRoot] = { _ in [] }
        /// (task, project); nil = could not read.
        var taskClosed: (String, String) async -> Bool?
        var denied: (UUID, GuardBlock) -> Void
        /// Whether this holder is no tab but a landing that still uses what it took. Its lock is then kept,
        /// and ends like that of a closed tab once this says no, also after a crash of the app.
        var isLanding: (UUID) -> Bool = { _ in false }
        /// Project → the files of a landing that stopped halfway in its main checkout, until they are as main has
        /// them. Asked on each commit, so it must answer from memory.
        var halfLanding: (String) -> [String] = { _ in [] }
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
    private struct Refusal { var project: String, lane: String, file: String, task: String?, at: Date, byCommit: Bool }

    private struct Checkout {
        var root: String
        /// Whether the folder it was found from is its top, and not a folder in it.
        var isTop: Bool
        var exempt: [String]
        var ignoresCase: Bool
    }
    /// By folder: a project's key, or a branch lane's worktree.
    private var checkouts: [String: Checkout] = [:]
    private var checkoutReads: [String: Task<Void, Never>] = [:]
    private var checkoutFailedAt: [String: Date] = [:]
    /// Those of them that are projects.
    private var projects: Set<String> = []
    /// Project → branch lane → its worktree: the live ones, and any other where a lock is left.
    private var branches: [String: [String: String]] = [:]
    /// Worktree → when a sweep first found it gone.
    private var goneSince: [String: Date] = [:]

    private var lastSweep: Date?
    /// Project → its sweep under way. One each, so that a project whose reads hang holds up no other.
    private var sweeps: [String: Task<Void, Never>] = [:]
    /// How many times git has been asked, and project → file → the latest of those applied to it.
    private var readings = 0
    private var applied: [String: [Spot: Int]] = [:]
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
            let files = wanted(request.paths, in: me.scope)
            switch takeForTask(files, by: me.holder, in: me.scope.project) {
            case .granted:
                // A file that is never locked says nothing about what it was refused.
                if !files.isEmpty { refusals[me.holder.session] = nil }
                return Self.ok
            case .held(let blockers):
                if await freedByACommit(blockers, in: me.scope, &check) { continue }
                let first = blockers[0], text = denial(first, to: me.scope)
                let file = refuse(me, files, by: first, text)
                log("denied \(LockText.shownName(me.holder.agentName)) an edit of \(LockText.shown(file)): held by \(LockText.shownName(first.holder.agentName))")
                return WireLockReply(status: Status.held, text: text, locks: wire(blockers, me.scope.project))
            case .landing(let hold):
                let reply = stopped(by: hold, files, me)
                log("denied \(LockText.shownName(me.holder.agentName)) an edit: \((reply.text ?? "").components(separatedBy: "\n")[0])")
                return reply
            }
        }
    }

    /// No agent is in the way, so none is named and nobody is marked as blocked by one.
    private func stopped(by hold: LandingHold, _ wanted: [Wanted], _ me: Standing) -> WireLockReply {
        // A file that another landing stops would be named with the wrong branch.
        let path = wanted.first { $0.lane == LockHolder.mainLane }?.resources.first { resource in
            table(me.scope.project).landing(blocking: [resource], by: me.holder.working(in: LockHolder.mainLane))?.run == hold.run
        }
        return WireLockReply(status: Status.held, text: LockText.landing(hold, path: path ?? "", top: me.scope.top(of: LockHolder.mainLane),
                                                                          canWait: me.scope.canWait))
    }

    /// The pre-commit guard: takes no lock, and refuses only a managed caller. A commit is judged in the
    /// lane it is made in; in a checkout that is no lane's, such as a landing's, it is let through.
    private func check(_ request: WireLockRequest, _ caller: ControlCaller) async -> WireLockReply {
        guard let session = Self.session(caller), inputs.managed(session) != nil else {
            logHandRunCommit(request, caller)
            return Self.ok
        }
        var check = Recheck()
        while true {
            guard let me = standing(caller) else { return Self.unmanaged }
            let project = me.scope.project
            guard let lane = me.scope.lane(at: request.checkout) else { return Self.ok }
            let files = staged(request.paths, in: project, lane)
            // What git left of a landing is untested code, and `git add -A` would take it for the agent's own.
            if lane.name == LockHolder.mainLane {
                let half = inputs.halfLanding(project), isCaseless = lane.checkout.ignoresCase
                let named = Set(isCaseless ? half.map { $0.lowercased() } : half)
                let taken = files.resources.filter { named.contains(isCaseless ? $0.lowercased() : $0) }
                if !taken.isEmpty {
                    log("refused \(LockText.shownName(me.holder.agentName)) a commit of \(taken.joined(separator: ", ")), left by a landing that stopped halfway")
                    return WireLockReply(status: Status.held, text: LockText.halfLanding(taken))
                }
            }
            let blockers = blocking([files], by: me.holder, in: project)
            if blockers.isEmpty {
                // A refused commit held a file by mistake (`git add -A`) unless an edit of it was refused too.
                keepRefusals(of: session) {
                    !$0.byCommit && !($0.project == project && $0.lane == lane.name && files.resources.contains($0.file))
                }
                return Self.ok
            }
            if await freedByACommit(blockers, in: me.scope, &check) { continue }
            let text = LockText.refusedCommit(blockers, top: me.scope.top(of: lane.name), canWait: me.scope.canWait, isOpen: isOpen)
            refuse(me, [files], by: blockers[0], text, byCommit: true)
            log("refused \(LockText.shownName(me.holder.agentName)) a commit of \(Self.names(blockers))")
            return WireLockReply(status: Status.held, text: text, locks: wire(blockers, project))
        }
    }

    private func logHandRunCommit(_ request: WireLockRequest, _ caller: ControlCaller) {
        guard let root = request.checkout.flatMap(CheckoutPath.real) else { return }
        let nobody = Self.nobody(Self.session(caller) ?? UUID())
        for project in tables.keys.sorted() where inputs.isEnabled(project) {
            guard let lane = lanes(of: project).first(where: { $0.checkout.root == root }) else { continue }
            let held = blocking([staged(request.paths, in: project, lane)], by: nobody, in: project)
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
            let session = me.holder.session, project = me.scope.project
            let wanted = wanted(request.paths, in: me.scope, tokens: true)
            var blockers: [LockEntry] = [], landing: LandingHold?
            switch refusal(of: wanted, mode: .exclusive, by: me.holder, in: project) {
            case .held(let found)?: blockers = found
            case .landing(let found)?: landing = found
            case .granted?, nil:
                let plain = wanted.map { Wanted(lane: $0.lane, resources: $0.resources.filter { !$0.contains("*") && !$0.contains("?") }) }
                let taken = grant(plain, mode: .exclusive, by: me.holder, byHand: false, in: project)
                waits.clear(session)
                refusals[session] = nil
                return WireLockReply(status: Status.ok, locks: wire(taken, project))
            }
            let circles = wanted.map { (wanted: $0, circle: waits.circle(caller: me.holder.working(in: $0.lane), on: $0.resources, table: table(project), now: now())) }
            // What the caller is to commit first may be committed, with nobody asking git about it.
            let awaited = circles.flatMap { $0.circle?.mine ?? [] }
            if await freedByACommit(blockers + awaited, in: me.scope, &check) { continue }
            for (wanted, circle) in circles {
                guard let circle else { continue }
                // A file that reads clean is freed soon with nothing more done, so that wait does end.
                let mine = circle.mine.filter { $0.cleanSince == nil }
                guard !mine.isEmpty else { continue }
                let top = { (entry: LockEntry) in me.scope.top(of: entry.holder.lane) }
                let other = blocking([wanted], by: me.holder, in: project).first?.holder.agentName ?? "another agent"
                let text = circle.landing.map { LockText.deadlock(mine, landing: $0, top: top) } ?? LockText.deadlock(mine, with: other, top: top)
                waits.clear(session)
                return WireLockReply(status: Status.deadlock, text: text, locks: wire(mine, project))
            }
            // One it has given up, in another lane, must close no circle.
            waits.clear(session)
            for wanted in wanted { waits.wait(me.holder.working(in: wanted.lane), on: wanted.resources, until: now() + LockTiming.waiter) }
            if let landing { return stopped(by: landing, wanted, me) }
            let text = denial(blockers[0], to: me.scope)
            refuse(me, wanted, by: blockers[0], text)
            return WireLockReply(status: Status.held, text: text, locks: wire(blockers, project))
        }
    }

    /// Notes that `me` is refused one of `wanted`, which `blocker` holds, and tells the app. Returns which.
    @discardableResult
    private func refuse(_ me: Standing, _ wanted: [Wanted], by blocker: LockEntry, _ text: String, byCommit: Bool = false) -> String {
        let spot = wanted.lazy.flatMap { one in one.resources.lazy.map { Spot(lane: one.lane, path: $0) } }.first {
            blocking([Wanted(lane: $0.lane, resources: [$0.path])], by: me.holder, in: me.scope.project).contains(blocker)
        } ?? Spot(blocker)
        keepRefusals(of: me.holder.session) { $0.byCommit != byCommit }
        refusals[me.holder.session, default: []].append(Refusal(project: me.scope.project, lane: spot.lane, file: spot.path, task: me.holder.task,
                                                                at: now(), byCommit: byCommit))
        inputs.denied(me.holder.session, GuardBlock(file: spot.path, pattern: blocker.resource, holder: blocker.holder.agentName,
                                                    message: text.components(separatedBy: "\n")[0]))
        return spot.path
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
            let wanted = wanted(request.paths, in: me.scope, tokens: true)
            switch take(wanted, mode: request.shared == true ? .shared : .exclusive, by: me.holder, byHand: true, in: me.scope.project) {
            case .granted(let taken):
                waits.clear(session)
                if !taken.isEmpty { refusals[session] = nil }
                let text = taken.isEmpty ? "Nothing was locked: these files are never locked, or are not in this project." : nil
                return WireLockReply(status: Status.ok, text: text, locks: wire(taken, me.scope.project))
            case .held(let blockers):
                if await freedByACommit(blockers, in: me.scope, &check) { continue }
                return WireLockReply(status: Status.held, text: denial(blockers[0], to: me.scope), locks: wire(blockers, me.scope.project))
            case .landing(let hold): return stopped(by: hold, wanted, me)
            }
        }
    }

    /// A tab frees its own locks and those of its task, in its own project. A human's shell frees
    /// anyone's, in the checkout the request names, so leaving it out cannot free every project.
    private func release(_ request: WireLockRequest, _ caller: ControlCaller) -> WireLockReply {
        let session = Self.session(caller), task = session.flatMap { inputs.managed($0)?.holder.task }
        var scopes: [Scope] = []
        if session != nil {
            guard let own = home(of: caller).flatMap(scope(of:)) else { return Self.unmanaged }
            scopes = [own]
        } else if caller == .human {
            if let root = request.checkout.flatMap(CheckoutPath.real) { scopes = tables.keys.sorted().compactMap { scope(of: $0, at: root) } }
            guard !scopes.isEmpty else {
                return WireLockReply(status: Status.unmanaged, text: "Run this in the project whose locks you want to release.")
            }
        } else {
            return Self.unmanaged
        }
        var freed: [WireLock] = [], refusal: String?, refused: [WireLock] = []
        for scope in scopes {
            let project = scope.project, wanted = wanted(request.paths, in: scope, tokens: true)
            let named = table(project).entries.filter { entry in
                guard request.all != true else {
                    return session.map { entry.holder.session == $0 } ?? (entry.holder.lane == scope.own.name)
                }
                return wanted.contains { ($0.lane == entry.holder.lane || Self.isToken(entry.resource)) && $0.resources.contains(entry.resource) }
            }
            // The task's last agent may have left one behind, which the task's new agent must be able to end.
            let mine = named.filter { session == nil || $0.holder.session == session || (task != nil && $0.holder.task == task) }
            let theirs = named.filter { e in
                !mine.contains { $0.resource == e.resource && ($0.holder.lane == e.holder.lane || Self.isToken(e.resource)) }
            }
            refusal = refusal ?? theirs.first.map { denial($0, to: scope) }
            refused += wire(theirs, project)
            guard !mine.isEmpty else { continue }
            drop(mine, from: project)
            freed += wire(mine, project)
            log("released \(Self.names(mine)) by hand")
        }
        if let refusal { return WireLockReply(status: Status.held, text: refusal, locks: refused) }
        return WireLockReply(status: Status.ok, locks: freed)
    }

    /// The project a path names; else the caller's own; else every project.
    private func list(_ request: WireLockRequest, _ caller: ControlCaller) -> WireLockReply {
        var projects = tables.keys.sorted()
        if !request.paths.isEmpty {
            projects = projects.filter { project in
                request.paths.contains { path in
                    if Self.key(path) == project { return true }
                    return lanes(of: project).contains { CheckoutPath.real(path) == $0.checkout.root || CheckoutPath.relative(path, to: $0.checkout.root) != nil }
                }
            }
        } else if request.all != true, let own = home(of: caller)?.project {
            projects = projects.filter { $0 == own }
        }
        return WireLockReply(status: Status.ok, locks: projects.flatMap { wire(table($0).entries, $0) })
    }

    /// Every lock on the named paths, the caller's own included. `held` when there is one. A tab asks
    /// about its own project; a shell about the project a path is in, or the checkout it names.
    private func why(_ request: WireLockRequest, _ caller: ControlCaller) -> WireLockReply {
        let home = home(of: caller), isTab = home != nil
        let root = request.checkout.flatMap(CheckoutPath.real)
        var scopes: [Scope] = []
        if let home {
            guard let own = scope(of: home) else { return Self.unmanaged }
            scopes = [own]
        } else {
            scopes = projects.sorted().compactMap { scope(of: $0, at: root) }
        }
        var lines: [String] = [], locks: [WireLock] = []
        for path in request.paths {
            for scope in scopes {
                var spellings = Spellings()
                guard let (lane, resource) = locate(path, in: scope, tokens: isTab || root != nil, &spellings) else { continue }
                if isExempt(resource, lane.checkout) { lines.append("\(LockText.shown(resource)) is never locked."); break }
                let held = blocking([Wanted(lane: lane.name, resources: [resource])], by: Self.nobody(UUID()), in: scope.project)
                lines += held.isEmpty ? ["Nobody is editing \(LockText.shown(resource))."] : held.map { LockText.editing($0) + "." }
                locks += wire(held, scope.project)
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
                let locks = table.blocking([refusal.file], mode: .exclusive, by: claim.holder.working(in: refusal.lane)).filter { $0.since <= refusal.at }
                for lock in locks { waiters[Stamp(lock), default: []].insert(claim.holder.agentName) }
                return !locks.isEmpty
            }
        }
        return waiters
    }

    /// The files `session` holds, tokens such as `stack:db` left out. One in a checkout other than its own
    /// is named in full, or its reader would look for it in the wrong one.
    func paths(heldBy session: UUID) -> [String] {
        guard isWriter() else { return [] }
        let own = inputs.managed(session)?.holder.lane ?? LockHolder.mainLane
        var paths: Set<String> = []
        for (project, table) in tables {
            let held = table.entries.filter { $0.holder.session == session && !Self.isToken($0.resource) }
            let lanes = held.allSatisfy { $0.holder.lane == own } ? [] : lanes(of: project)
            for entry in held {
                let top = entry.holder.lane == own ? nil : lanes.first { $0.name == entry.holder.lane }?.checkout.root
                paths.insert((top.map { $0 + "/" } ?? "") + entry.resource)
            }
        }
        return paths.sorted()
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

    /// Stops new edits of the files a landing is about to change on main. A commit is never stopped.
    func hold(_ hold: LandingHold, project: String) {
        let key = Self.key(project)
        asWriter { service, _ in
            // Git's spelling of a file need not be the one it was locked under, and the table compares letters.
            let spellings = service.spellings(in: key, LockHolder.mainLane, ignoresCase: CheckoutPath.ignoresCase(key))
            var hold = hold
            hold.paths = Set(hold.paths.map { spellings[$0.lowercased()] ?? $0 })
            service.change(key) { $0.hold(hold) }
            return 0
        }
    }

    func endHold(run: UUID, project: String) {
        let key = Self.key(project)
        asWriter { service, _ in service.change(key) { $0.endHold(run: run) } == nil ? 0 : 1 }
    }

    /// The locks that this landing waits for. Nil while they are not known, until `isReady`: that is not "none".
    func inTheWay(of run: UUID, project: String) -> [LockEntry]? { isWriter() ? table(Self.key(project)).inTheWay(of: run) : nil }

    /// Nil while they are not known, until `isReady`: that is not "none".
    func holds(project: String) -> [LandingHold]? { isWriter() ? table(Self.key(project)).holds : nil }

    /// The projects whose files a landing holds. Nil while they are not known.
    func landingProjects() -> [String]? { isWriter() ? tables.filter { !$0.value.holds.isEmpty }.keys.sorted() : nil }

    /// The locks on any of `files` in one lane's checkout, whoever holds them. Nil while they are not known.
    func holders(of files: [String], lane: String, project: String) -> [LockEntry]? {
        guard isWriter() else { return nil }
        let key = Self.key(project)
        let spellings = spellings(in: key, lane, ignoresCase: CheckoutPath.ignoresCase(key))
        let nobody = LockHolder(session: UUID(), agentName: "", task: nil, lane: lane)
        return table(key).blocking(files.map { spellings[$0.lowercased()] ?? $0 }, mode: .exclusive, by: nobody)
    }

    /// Takes a token for a landing, as Flight Deck itself. Answers who has it instead: nobody when it was
    /// taken, nil while that is not known. `releaseAll(session:)` gives it back.
    func take(token: String, forLanding id: UUID, project: String) -> [LockEntry]? {
        guard isWriter() else { return nil }
        let key = Self.key(project), holder = LockHolder(session: id, agentName: "Flight Deck", task: nil, lane: LockHolder.mainLane)
        if table(key).entries.contains(where: { $0.resource == token && $0.holder.session == id }) { return [] }
        switch take([Wanted(lane: holder.lane, resources: [token])], mode: .exclusive, by: holder, byHand: true, in: key) {
        case .granted: return []
        case .held(let blockers): return blockers
        case .landing: return nil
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
        for project in branches.keys {
            let wanted = Set(inputs.lanes(project).map(\.lane) + table(project).entries.map(\.holder.lane))
            branches[project] = branches[project]?.filter { wanted.contains($0.key) }
        }
        for project in tables.keys.sorted() {
            let held = Set(table(project).entries.map(Spot.init))
            applied[project] = applied[project]?.filter { held.contains($0.key) }
            guard !held.isEmpty, sweeps[project] == nil else { continue }
            sweeps[project] = Task { [weak self] in
                await self?.sweepCommits(project)
                await self?.sweepClosedTasks(project)
                self?.sweeps[project] = nil
            }
        }
    }

    /// Reads a checkout ahead of its first request, which could not wait for it and would be answered
    /// `unmanaged`: the project's, and `root`, the worktree of one of its branch lanes.
    func prepare(project: String, root: String? = nil) {
        let project = Self.key(project)
        _ = checkout(at: project)
        guard let root = root.map(Self.key), root != project else { return }
        // It may have been looked for before the worktree was made.
        checkoutFailedAt[root] = nil
        _ = checkout(at: root, isLane: true)
    }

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
            if inputs.isLanding(session) {
                (gone[session], idle[session]) = (nil, nil)
                continue
            }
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
        let held = Set(table(project).entries.map(\.holder.lane))
        for (lane, folder) in folders(of: project) where held.contains(lane) {
            if lane != LockHolder.mainLane, isGone(folder, of: project) {
                freeFiles(in: lane, at: folder, of: project)
                continue
            }
            goneSince[folder] = nil
            guard let checkout = await readCheckout(folder, isLane: lane != LockHolder.mainLane) else { continue }
            if let exempt = await git.readExemptGlobs(in: checkout.root) { checkouts[folder]?.exempt = exempt }
            await settle(table(project).entries.filter { $0.holder.lane == lane }, in: project, Lane(name: lane, checkout: checkout),
                         within: CheckoutGit.patience)
        }
    }

    /// Whether a lane's worktree is surely gone: there is no such folder, whatever git says. While the
    /// project's own is missing too, the volume they are on may only be away.
    private func isGone(_ folder: String, of project: String) -> Bool {
        func isMissing(_ path: String) -> Bool {
            var info = stat()
            return stat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
        }
        return isMissing(folder) && !isMissing(project)
    }

    /// A lock on a file of a worktree that is gone protects nothing. Freed once that is seen twice, as far
    /// apart as the readings that free a clean file, with no edit since. A token is no file there, and stays.
    private func freeFiles(in lane: String, at folder: String, of project: String) {
        let files = table(project).entries.filter { $0.holder.lane == lane && !Self.isToken($0.resource) }
        guard let first = goneSince[folder], files.allSatisfy({ $0.touchedAt <= first }) else { goneSince[folder] = now(); return }
        guard now().timeIntervalSince(first) >= LockTable.cleanGap else { return }
        let freed = drop(files, from: project)
        if !freed.isEmpty { log("freed \(Self.names(freed)): the worktree \(LockText.shown(folder)) is gone") }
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
    private func freedByACommit(_ blockers: [LockEntry], in scope: Scope, _ check: inout Recheck) async -> Bool {
        let fresh = blockers.filter { !check.asked.contains(Stamp($0)) }
        func left() -> TimeInterval { ContinuousClock.now.duration(to: check.deadline) / .seconds(1) }
        guard !fresh.isEmpty, left() > 0 else { return false }
        check.asked.formUnion(fresh.map(Stamp.init))
        for lane in scope.lanes where left() > 0 {
            await settle(fresh.filter { $0.holder.lane == lane.name }, in: scope.project, lane, within: left())
        }
        return true
    }

    /// Asks git about `entries`, all of one lane, in its checkout: all at once, then, when that fails,
    /// about each path in the time that is left. One that git cannot read (its Git LFS filter cannot run)
    /// must not keep the others locked.
    private func settle(_ entries: [LockEntry], in project: String, _ lane: Lane, within seconds: TimeInterval) async {
        let entries = entries.filter { !$0.byHand }
        guard !entries.isEmpty else { return }
        let deadline = ContinuousClock.now + .seconds(seconds)
        if await read(entries, in: project, lane, within: seconds) { return }
        log("could not read git status in \(LockText.shown(lane.checkout.root))")
        let byPath = Dictionary(grouping: entries, by: \.resource)
        guard byPath.count > 1 else { return }
        for path in byPath.keys.sorted() {
            let left = ContinuousClock.now.duration(to: deadline) / .seconds(1)
            guard left > 0 else { return }
            _ = await read(byPath[path] ?? [], in: project, lane, within: left)
        }
    }

    /// Asks git about `entries` and applies the answer to those that are still the same lock. Each is
    /// judged as it was when asked about. An answer that comes after a later one was applied to its path
    /// is dropped. When git cannot be read, nothing changes and this is false.
    private func read(_ entries: [LockEntry], in project: String, _ lane: Lane, within seconds: TimeInterval) async -> Bool {
        let at = now(), paths = Set(entries.map(\.resource))
        readings += 1
        let reading = readings
        guard let dirty = await git.dirty(paths.sorted(), in: lane.checkout.root, within: seconds) else { return false }
        let current = paths.filter { applied[project]?[Spot(lane: lane.name, path: $0)] ?? 0 < reading }
        for path in current { applied[project, default: [:]][Spot(lane: lane.name, path: path)] = reading }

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

    /// The checkout a folder is in, if it is known; else starts reading it and answers nil. A lane's folder
    /// must be its top: in one that is not, git found some checkout around it, whose files are not the lane's.
    private func checkout(at folder: String, isLane: Bool = false) -> Checkout? {
        if !isLane { projects.insert(folder) }
        if let known = checkouts[folder], known.isTop || !isLane { return known }
        if let failed = checkoutFailedAt[folder], abs(now().timeIntervalSince(failed)) < LockTiming.checkoutRetry { return nil }
        if checkoutReads[folder] == nil {
            checkoutReads[folder] = Task { [weak self, git] in
                let root = await git.topLevel(of: folder)
                var exempt: [String] = []
                if let root { exempt = await git.exemptGlobs(in: root) }
                self?.didRead(folder, root: root, exempt: exempt)
            }
        }
        return nil
    }

    private func didRead(_ folder: String, root: String?, exempt: [String]) {
        checkoutReads[folder] = nil
        let isTop = root != nil && root == CheckoutPath.real(folder)
        checkoutFailedAt[folder] = isTop ? nil : now()
        guard let root else { return saveLive() }
        checkouts[folder] = Checkout(root: root, isTop: isTop, exempt: exempt, ignoresCase: CheckoutPath.ignoresCase(root))
        saveLive()
    }

    /// Writes where a swarm is live, if that changed. Of a project that is off, nothing is.
    private func saveLive() {
        guard isWriter() else { return }
        var live: Set<String> = []
        for project in Set(liveProjects.map(Self.key)) where inputs.isEnabled(project) {
            let worktrees = inputs.lanes(project).filter { $0.lane != LockHolder.mainLane }.map { Self.key($0.root) }
            for folder in [project] + worktrees {
                if let checkout = checkout(at: folder, isLane: folder != project) { live.insert(checkout.root); continue }
                // What the last run wrote stands until this one knows better.
                if savedLive == nil, checkoutReads[folder] != nil { return }
            }
        }
        if live != savedLive, store.saveLive(live) { savedLive = live }
    }

    private func readCheckout(_ folder: String, isLane: Bool) async -> Checkout? {
        if let known = checkout(at: folder, isLane: isLane) { return known }
        await checkoutReads[folder]?.value
        return checkouts[folder].flatMap { $0.isTop || !isLane ? $0 : nil }
    }

    // MARK: Who and what

    private struct Lane { var name: String; var checkout: Checkout }

    /// What one request sees of a project: its lanes whose checkouts are known, and the one it comes from.
    private struct Scope {
        var project: String
        var lanes: [Lane]
        var own: Lane
        /// Whether the caller may `lock wait`: it has a task.
        var canWait: Bool

        /// The lane that works in `checkout`, nil when none does. With none given, the request's own.
        func lane(at checkout: String?) -> Lane? {
            guard let checkout else { return own }
            let root = CheckoutPath.real(checkout)
            return lanes.first { $0.checkout.root == root }
        }

        /// The top of a lane's checkout where that is not the one the request comes from, as `LockText` asks.
        func top(of lane: String) -> String? {
            lane == own.name ? nil : lanes.first { $0.name == lane }?.checkout.root
        }
    }

    private struct Standing { var holder: LockHolder; var scope: Scope }

    /// What a request names in one lane: files as the table spells them, and tokens.
    private struct Wanted { var lane: String; var resources: [String] }

    /// Lowercased path → the table's own spelling of it. Empty where case counts.
    private typealias Spellings = [String: [String: String]]

    /// Each lane's folder, main first.
    private func folders(of project: String) -> [(lane: String, folder: String)] {
        for live in inputs.lanes(project) where live.lane != LockHolder.mainLane {
            branches[project, default: [:]][live.lane] = Self.key(live.root)
        }
        return [(LockHolder.mainLane, project)] + (branches[project] ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private func lanes(of project: String) -> [Lane] {
        folders(of: project).compactMap { lane, folder in
            checkout(at: folder, isLane: lane != LockHolder.mainLane).map { Lane(name: lane, checkout: $0) }
        }
    }

    /// Who the caller is and where it works, whether or not that checkout is known. `orTab`: a tab with no
    /// claim too, which works in main.
    private func home(of caller: ControlCaller, orTab: Bool = true) -> Managed? {
        guard let session = Self.session(caller) else { return nil }
        if let claim = inputs.managed(session) {
            let home = Managed(holder: claim.holder, project: Self.key(claim.project), root: Self.key(claim.root))
            if home.holder.lane != LockHolder.mainLane { branches[home.project, default: [:]][home.holder.lane] = home.root }
            return home
        }
        guard orTab, let tab = inputs.tab(session) else { return nil }
        return Managed(holder: LockHolder(session: session, agentName: tab.name, task: nil, lane: LockHolder.mainLane), project: Self.key(tab.project))
    }

    /// Nil when the checkout it works in is not known.
    private func scope(of home: Managed) -> Scope? {
        let lanes = lanes(of: home.project)
        return lanes.first { $0.name == home.holder.lane }
            .map { Scope(project: home.project, lanes: lanes, own: $0, canWait: home.holder.task != nil) }
    }

    /// A project as seen from the checkout at `root`, nil when none of its lanes works there. With no
    /// `root`, as seen from its first.
    private func scope(of project: String, at root: String?) -> Scope? {
        let lanes = lanes(of: project)
        return lanes.first { root == nil || $0.checkout.root == root }
            .map { Scope(project: project, lanes: lanes, own: $0, canWait: false) }
    }

    /// The caller's claim and where it works; nil = unmanaged. `orTab` also takes a tab with no claim.
    private func standing(_ caller: ControlCaller, orTab: Bool = false) -> Standing? {
        guard let home = home(of: caller, orTab: orTab), inputs.isEnabled(home.project), let scope = scope(of: home) else { return nil }
        return Standing(holder: home.holder, scope: scope)
    }

    /// The lockable resources among absolute `paths`, by lane: each in a lane's checkout and not exempt there.
    private func wanted(_ paths: [String], in scope: Scope, tokens: Bool = false) -> [Wanted] {
        var wanted: [Wanted] = [], spellings = Spellings()
        for path in paths {
            guard let (lane, resource) = locate(path, in: scope, tokens: tokens, &spellings), !isExempt(resource, lane.checkout) else { continue }
            if let i = wanted.firstIndex(where: { $0.lane == lane.name }) {
                wanted[i].resources.append(resource)
            } else {
                wanted.append(Wanted(lane: lane.name, resources: [resource]))
            }
        }
        return wanted
    }

    /// The lane whose checkout a path is in, and the path there. A worktree may be inside another checkout,
    /// so the longest root around the path wins. A token is one thing in every lane.
    private func locate(_ path: String, in scope: Scope, tokens: Bool, _ spellings: inout Spellings) -> (lane: Lane, resource: String)? {
        if tokens, Self.isToken(path) { return (scope.own, path) }
        guard let full = CheckoutPath.real(path),
              let lane = scope.lanes.filter({ CheckoutPath.isBelow($0.checkout.root, real: full) })
                  .max(by: { $0.checkout.root.utf8.count < $1.checkout.root.utf8.count }),
              let resource = CheckoutPath.relative(real: full, to: lane.checkout.root) else { return nil }
        return (lane, spelled(resource, in: scope.project, lane, &spellings))
    }

    /// The same for paths from git's index, already relative. Links are not followed: a commit of a
    /// link changes the link.
    private func staged(_ paths: [String], in project: String, _ lane: Lane) -> Wanted {
        var spellings = Spellings()
        return Wanted(lane: lane.name, resources: paths.map { spelled($0, in: project, lane, &spellings) }.filter { !isExempt($0, lane.checkout) })
    }

    /// The table's own spelling of a path that differs from one there only in case, where case is
    /// ignored: a file that is not on disk yet, or that git's index names another way, has no other.
    private func spelled(_ path: String, in project: String, _ lane: Lane, _ known: inout Spellings) -> String {
        let spellings = known[lane.name] ?? spellings(in: project, lane.name, ignoresCase: lane.checkout.ignoresCase)
        known[lane.name] = spellings
        return spellings.isEmpty ? path : spellings[path.lowercased()] ?? path
    }

    private func spellings(in project: String, _ lane: String, ignoresCase: Bool) -> [String: String] {
        guard ignoresCase else { return [:] }
        var spellings: [String: String] = [:]
        let table = table(project)
        if lane == LockHolder.mainLane {
            for path in table.holds.flatMap(\.paths) { spellings[path.lowercased()] = path }
        }
        // The first of two, and a lock before a landing.
        for entry in table.entries.reversed() where entry.holder.lane == lane { spellings[entry.resource.lowercased()] = entry.resource }
        return spellings
    }

    private func isExempt(_ resource: String, _ checkout: Checkout) -> Bool {
        LockExemptions.isExempt(resource, extra: checkout.exempt) {
            FileManager.default.fileExists(atPath: checkout.root + "/" + $0)
        }
    }

    private func denial(_ entry: LockEntry, to scope: Scope) -> String {
        LockText.denied(entry, top: scope.top(of: entry.holder.lane), canWait: scope.canWait, isOpen: isOpen)
    }

    private func isOpen(_ session: UUID) -> Bool { inputs.tab(session) != nil }

    private static func key(_ project: String) -> String { FlywheelObserveService.key(project) }

    private static func session(_ caller: ControlCaller) -> UUID? {
        if case .session(let id) = caller { return id }
        return nil
    }

    private static func nobody(_ session: UUID) -> LockHolder {
        LockHolder(session: session, agentName: "", task: nil, lane: LockHolder.mainLane)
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
        var spot: Spot, session: UUID, since: Date, touchedAt: Date
        init(_ entry: LockEntry) {
            spot = Spot(entry); session = entry.holder.session; since = entry.since; touchedAt = entry.touchedAt
        }
    }

    /// One file: a path in one lane's checkout.
    private struct Spot: Hashable {
        var lane: String, path: String
        init(lane: String, path: String) { self.lane = lane; self.path = path }
        init(_ entry: LockEntry) { self.init(lane: entry.holder.lane, path: entry.resource) }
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
        for (project, table) in tables where !table.entries.isEmpty { _ = checkout(at: project) }
        let waiting = pending
        pending = []
        for act in waiting { act(self) }
        return true
    }

    @discardableResult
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

    /// Who holds any of what is wanted, each lane's in that lane.
    private func blocking(_ wanted: [Wanted], mode: LockMode = .exclusive, by holder: LockHolder, in project: String) -> [LockEntry] {
        let table = table(project)
        return wanted.flatMap { table.blocking($0.resources, mode: mode, by: holder.working(in: $0.lane)) }
    }

    /// Why none of what is wanted can be taken; nil when all of it can. An agent is named before a landing.
    private func refusal(of wanted: [Wanted], mode: LockMode, by holder: LockHolder, in project: String) -> LockOutcome? {
        let blockers = blocking(wanted, mode: mode, by: holder, in: project)
        if !blockers.isEmpty { return .held(blockers) }
        let table = table(project)
        return wanted.lazy.compactMap { table.landing(blocking: $0.resources, by: holder.working(in: $0.lane)) }.first.map { .landing($0) }
    }

    /// Takes what nothing refuses. A lock in one lane never stops one in another, so each lane's is taken alone.
    private func grant(_ wanted: [Wanted], mode: LockMode, by holder: LockHolder, byHand: Bool, in project: String) -> [LockEntry] {
        change(project) { table in
            wanted.flatMap { one -> [LockEntry] in
                guard case .granted(let taken) = table.take(one.resources, mode: mode, by: holder.working(in: one.lane), byHand: byHand, at: now()) else { return [] }
                return taken
            }
        }
    }

    /// All of it, in every lane, or none.
    private func take(_ wanted: [Wanted], mode: LockMode, by holder: LockHolder, byHand: Bool, in project: String) -> LockOutcome {
        refusal(of: wanted, mode: mode, by: holder, in: project) ?? .granted(grant(wanted, mode: mode, by: holder, byHand: byHand, in: project))
    }

    /// An edit's lock, taken for the caller's task. A caller with none is told what it would be, and takes nothing.
    private func takeForTask(_ wanted: [Wanted], by holder: LockHolder, in project: String) -> LockOutcome {
        guard holder.task == nil else { return take(wanted, mode: .exclusive, by: holder, byHand: false, in: project) }
        return refusal(of: wanted, mode: .exclusive, by: holder, in: project) ?? .granted([])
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

private extension LockHolder {
    /// The same holder for a file in that lane's checkout.
    func working(in lane: String) -> LockHolder {
        var holder = self
        holder.lane = lane
        return holder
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
