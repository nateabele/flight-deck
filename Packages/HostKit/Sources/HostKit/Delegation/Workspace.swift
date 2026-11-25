import Foundation

/// Host: the per-controller workspace store (spec §4.1, §4.4–§4.7).
///
/// ```
/// <root>/workspaces/<controller>/<repo-root-commit>/
///   store.git/                                  bare object store
///     refs/fd/heads/<wt-key>                    the local HEAD each worktree last sent
///     refs/fd/snapshots/<wt-key>/<n>            the last K snapshots per worktree
///     refs/fd/results/<run-id>                  result commits until acked or 24h old
///     fd-results/<run-id>                       "this run changed nothing", same lifetime
///     worktrees/<n>/flightdeck-excludes         the controller's excludes, per slot
///   checkouts/<wt-key>-<slot>/<worktree-name>/  one `git worktree` per pool slot
///     <submodule path>/                         a `git worktree` of that submodule's cache
///   checkouts/<wt-key>-<slot>/<dest>/           a companion repo (`--include-repo`) whose dest
///                                               is beside the worktree (`../jsengine`): a
///                                               `git worktree` of that repo's own store
///   checkouts/<wt-key>-<slot>/.fd-last-used     when a lease last took or gave back the slot
///   checkouts/<wt-key>-<slot>/.fd-companions    the dests placed here, so the next apply can
///                                               remove the ones it no longer asks for
/// <root>/submodules/<controller>/<name>-<hash>.git   one bare cache per submodule URL
///     refs/fd/pins/<commit>                     every commit a slot has had checked out
///     worktrees/<n>/                            one per slot and path it is placed at
/// <root>/runs/<run-id>/artifacts.tar            captured artifacts
/// ```
///
/// Every method shells out to git and may take minutes (a first sync, a big checkout). They
/// all run git on a global dispatch queue, never on the caller's executor, so a caller on an
/// event loop (NIO, the Darwin transport) stays responsive; it must still not *block* waiting
/// for the result. `checkout` suspends, without holding a thread, while the pool is full.
///
/// Pool state (who holds which slot) is in memory: a hostd restart ends every run (hostd ends
/// them as it stops, and the next one kills whatever a crashed one left, before it hands out a
/// slot), so there is nothing to recover except the checkouts themselves, which
/// `existingCheckout` rediscovers from disk.
public final class Workspace: WorkspaceStore, @unchecked Sendable {
    public let root: URL
    public let poolSize: Int
    public let keep: Int
    public let resultTTL: TimeInterval
    /// `reapIdle` (and `gc`) delete a slot nobody has leased or released for this long
    /// (default 30 minutes). The host cannot see the controller's worktrees, so this is also
    /// how a slot for a worktree that no longer exists goes: it simply stops being used.
    public let checkoutIdleTTL: TimeInterval
    /// A repo (its object store, snapshots and any checkout) nobody has synced to or run for
    /// this long is deleted whole (default 24 hours). The next run of it syncs from scratch.
    public let snapshotTTL: TimeInterval
    let git: GitRunner
    /// Stamps each slot's `.fd-last-used`. Injected so tests can age a slot without waiting.
    let clock: @Sendable () -> Date
    /// Free and total bytes of the volume holding `root`, for `gc`'s high-water mark. Injected
    /// so tests can drive it; nil (unreadable) skips the high-water pass.
    let freeSpace: @Sendable (URL) -> VolumeSpace?

    private let lock = NSLock()
    private var pools: [PoolKey: [Int: Slot]] = [:]
    private var leases: [UUID: (key: PoolKey, slot: Int)] = [:]
    private var waiters: [PoolKey: [Waiter]] = [:]
    /// Checkouts waiting for a slot, oldest first. Only the head may take a free slot, so a run
    /// that queued first starts first, and a cancelled one leaves without reordering the rest.
    private var queues: [PoolKey: [UUID]] = [:]
    private var generation: [PoolKey: Int] = [:]
    private var storeLocks: [String: NSLock] = [:]
    /// Stores a `seed` is fetching into right now, by path (`StoreSeed.swift`). `tips` waits on
    /// the store's lock for these, so a sync that asks mid-seed gets the seeded tip.
    private var seeding: [String: Int] = [:]
    /// Test seam: runs as a checkout starts applying into its slot, off the lock (a slow apply).
    var applyHook: (@Sendable () -> Void)? {
        get { lock.withLock { _applyHook } }
        set { lock.withLock { _applyHook = newValue } }
    }
    private var _applyHook: (@Sendable () -> Void)?
    /// Test seam: runs as each submodule's fetch starts, inside its cache lock (a slow remote),
    /// with the submodule's path.
    var submoduleFetchHook: (@Sendable (String) -> Void)? {
        get { lock.withLock { _submoduleFetchHook } }
        set { lock.withLock { _submoduleFetchHook = newValue } }
    }
    private var _submoduleFetchHook: (@Sendable (String) -> Void)?
    /// Test seam: runs in `gc` as each slot directory is picked for eviction, before the lease
    /// check, off every lock (a run leasing the slot right then).
    var evictionHook: (@Sendable (URL) -> Void)? {
        get { lock.withLock { _evictionHook } }
        set { lock.withLock { _evictionHook = newValue } }
    }
    private var _evictionHook: (@Sendable (URL) -> Void)?
    /// Test seam: the `GIT_SSH_COMMAND` a seed fetches with, given the key and known_hosts
    /// files, so a test can stand in for GitHub with a local repo. Nil is the real ssh.
    var seedSSHHook: (@Sendable (_ key: URL, _ knownHosts: URL) -> String)? {
        get { lock.withLock { _seedSSHHook } }
        set { lock.withLock { _seedSSHHook = newValue } }
    }
    private var _seedSSHHook: (@Sendable (URL, URL) -> String)?
    /// Test seam: runs as `usage`'s walk starts measuring each directory (a slow disk).
    var usageWalkHook: (@Sendable (URL) -> Void)? {
        get { lock.withLock { _usageWalkHook } }
        set { lock.withLock { _usageWalkHook = newValue } }
    }
    private var _usageWalkHook: (@Sendable (URL) -> Void)?
    /// How long `usage` waits for its walk before answering from the last finished one. The
    /// controller would wait an hour (`LiveHostLink.bulkReplyTimeout`), and a person at
    /// `host ls --disk` should not.
    var usageBudget: TimeInterval {
        get { lock.withLock { _usageBudget } }
        set { lock.withLock { _usageBudget = newValue } }
    }
    private var _usageBudget: TimeInterval = 10
    /// The walk measuring each controller's usage right now, joined by every `usage` call made
    /// meanwhile, and the rows of the last one to finish.
    private var usageWalks: [UUID: UsageWalk] = [:]
    private var usageCache: [UUID: [WorkspaceUsage]] = [:]

    public init(root: URL, poolSize: Int = Limits.standard.maxCheckouts, keep: Int = 5, resultTTL: TimeInterval = 24 * 3600,
                checkoutIdleTTL: TimeInterval = Limits.standard.checkoutIdleTTL,
                snapshotTTL: TimeInterval = Limits.standard.snapshotTTL,
                clock: @escaping @Sendable () -> Date = { Date() },
                freeSpace: @escaping @Sendable (URL) -> VolumeSpace? = { Workspace.volumeSpace(at: $0) },
                git: GitRunner = GitRunner(isolated: true)) {
        self.root = root
        self.poolSize = poolSize
        self.keep = keep
        self.resultTTL = resultTTL
        self.checkoutIdleTTL = checkoutIdleTTL
        self.snapshotTTL = snapshotTTL
        self.clock = clock
        self.freeSpace = freeSpace
        self.git = git
    }

    /// Free and total bytes of the volume holding `url` (or its nearest existing ancestor: a
    /// fresh host has not created the state root yet). Foundation only, so HostKit stays
    /// Linux-clean: `statvfs` there, as `HostInfoProbe.diskFree` reads it; on macOS the volume
    /// resource keys.
    public static func volumeSpace(at url: URL) -> VolumeSpace? {
        var url = url
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        #if os(Linux)
        var s = statvfs()
        guard statvfs(url.path, &s) == 0 else { return nil }
        return VolumeSpace(available: Int64(s.f_bavail) * Int64(s.f_frsize), total: Int64(s.f_blocks) * Int64(s.f_frsize))
        #else
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let available = v.volumeAvailableCapacity, let total = v.volumeTotalCapacity else { return nil }
        return VolumeSpace(available: Int64(available), total: Int64(total))
        #endif
    }

    /// The host's retention knobs. hostd reads them from its environment (`from(environment:)`),
    /// which is how a host (a small cloud box) gets fewer checkouts than the default and a
    /// 16-vCPU one more; a project raises one worktree's maximum with a recipe's `pool`.
    public struct Limits: Equatable, Sendable {
        /// Checkouts of one worktree kept per host: also how many of its runs go at once.
        public var maxCheckouts: Int
        public var checkoutIdleTTL: TimeInterval
        public var snapshotTTL: TimeInterval

        /// 10 checkouts per worktree, reaped after 30 idle minutes, a repo after 24 hours.
        public static let standard = Limits(maxCheckouts: 10, checkoutIdleTTL: 30 * 60, snapshotTTL: 24 * 3600)

        /// `FLIGHTDECK_MAX_CHECKOUTS`, `FLIGHTDECK_CHECKOUT_IDLE_MINUTES` and
        /// `FLIGHTDECK_SNAPSHOT_TTL_HOURS`. A value that is not a positive number is ignored:
        /// a typo must not leave a host with no checkouts at all.
        public static func from(environment env: [String: String]) -> Limits {
            func positive(_ key: String) -> Int? { env[key].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil } }
            var limits = standard
            if let n = positive("FLIGHTDECK_MAX_CHECKOUTS") { limits.maxCheckouts = n }
            if let m = positive("FLIGHTDECK_CHECKOUT_IDLE_MINUTES") { limits.checkoutIdleTTL = TimeInterval(m) * 60 }
            if let h = positive("FLIGHTDECK_SNAPSHOT_TTL_HOURS") { limits.snapshotTTL = TimeInterval(h) * 3600 }
            return limits
        }
    }

    public func storeURL(controller: UUID, repoRoot: String) -> URL {
        repoDir(controller, repoRoot).appendingPathComponent("store.git")
    }

    private func repoDir(_ controller: UUID, _ repoRoot: String) -> URL {
        root.appendingPathComponent("workspaces/\(controller.uuidString)/\(repoRoot)")
    }

    private func checkoutsDir(_ key: PoolKey) -> URL { repoDir(key.controller, key.repoRoot).appendingPathComponent("checkouts") }

    private func slotPath(_ key: PoolKey, _ slot: Int, _ name: String) -> URL {
        // isDirectory: a URL built before the directory exists would otherwise lack the
        // trailing slash one built afterwards gets, and two leases on one slot compare unequal.
        checkoutsDir(key).appendingPathComponent("\(key.wtKey)-\(slot)/\(name)", isDirectory: true)
    }

    // MARK: - Sync (§4.3)

    public func tips(controller: UUID, repoRoot: String, wtKey: String) async throws -> [String] {
        let store = storeURL(controller: controller, repoRoot: try SyncName.objectID(repoRoot))
        let wtKey = try SyncName.validate(wtKey)
        return try await GitRunner.offload { [self] in
            // A seed in flight holds the store's lock for its fetch: answering before it ends
            // would be "no tips", and the controller would send the whole history it is fetching.
            func read() throws -> [String] {
                guard FileManager.default.fileExists(atPath: store.path) else { return [] }
                // Every worktree's head, not just this one's: two local clones of one repo share the
                // store (§4.1), and the more haves the controller can match, the smaller the bundle.
                // A seeded branch is one of these heads (`SeedName.storeRef`).
                let ids = try git.text(["for-each-ref", "--format=%(objectname)", "refs/fd/heads/", "refs/fd/snapshots/\(wtKey)/"], in: store)
                var seen = Set<String>()
                return ids.split(separator: "\n").map(String.init).filter { seen.insert($0).inserted }
            }
            return try isSeeding(store) ? withStore(store, read) : read()
        }
    }

    func beginSeed(_ store: URL) { lock.withLock { seeding[store.path, default: 0] += 1 } }

    func endSeed(_ store: URL) {
        lock.withLock {
            seeding[store.path, default: 1] -= 1
            if seeding[store.path] == 0 { seeding[store.path] = nil }
        }
    }

    func isSeeding(_ store: URL) -> Bool { lock.withLock { seeding[store.path] != nil } }

    public func receive(controller: UUID, bundle: URL, ref: SnapshotRef) async throws {
        let ref = try validated(ref)
        let store = storeURL(controller: controller, repoRoot: ref.repoRoot)
        try await GitRunner.offload { [self] in
            try withStore(store) {
                if !FileManager.default.fileExists(atPath: store.path) {
                    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
                    try git.run(["init", "-q", "--bare", store.path])
                }
                stampRepo(store.deletingLastPathComponent())
                let heads = try git.text(["bundle", "list-heads", bundle.path], in: store).split(separator: "\n")
                guard let head = heads.first(where: { $0.hasPrefix(ref.commit + " ") }) else {
                    throw SyncError.bundleLacksSnapshot(ref.commit)
                }
                let bundleRef = String(head.dropFirst(ref.commit.count + 1))
                let prefix = "refs/fd/snapshots/\(ref.wtKey)/"
                let numbers = try numbered(prefix, in: store)
                let next = (numbers.last ?? 0) + 1
                try git.run(["fetch", "-q", "--no-tags", "--no-write-fetch-head", bundle.path, "\(bundleRef):\(prefix)\(next)"],
                            in: store, timeout: GitRunner.longTimeout)
                // Early check, so a bad push fails at sync and not on the first checkout.
                let tree = try git.text(["rev-parse", "\(ref.commit)^{tree}"], in: store)
                guard tree == ref.tree else { throw SyncError.treeMismatch(expected: ref.tree, actual: tree) }
                var script = "update refs/fd/heads/\(ref.wtKey) \(try git.text(["rev-parse", "\(ref.commit)^"], in: store))\n"
                script += (numbers + [next]).dropLast(keep).map { "delete \(prefix)\($0)\n" }.joined()
                try git.run(["update-ref", "--stdin"], in: store, input: Data(script.utf8))
            }
        }
    }

    // MARK: - Pool (§4.4, §4.6)

    public func checkout(controller: UUID, ref: SnapshotRef, pin: Bool) async throws -> CheckoutLease {
        try await checkout(controller: controller, ref: ref, pin: pin, pool: nil, lane: nil)
    }

    public func checkout(controller: UUID, ref: SnapshotRef, pin: Bool, pool: Int?) async throws -> CheckoutLease {
        try await checkout(controller: controller, ref: ref, pin: pin, pool: pool, lane: nil)
    }

    /// `pool` overrides the slot count for this worktree (a recipe's `pool`); nil is `poolSize`.
    ///
    /// Same-snapshot runs share a slot; a pinned (service) checkout neither joins nor is joined,
    /// because a `service.sync` rewrites its tree in place and would pull it out from under a
    /// run. A different snapshot takes a free slot, preferring one already at that commit, or
    /// waits its turn in a FIFO queue until one is released. Cancelling the waiting task (how
    /// the runner cancels a queued run) throws `CancellationError` at once and drops it from the
    /// queue; the waiters behind it keep their order.
    ///
    /// `lane` (`flightdeck run --lane N`) names the slot: checkout `<wt-key>-N`, held alone. A
    /// lane never joins a slot a same-snapshot run holds and nothing joins it, so concurrent
    /// partitions of one worktree each own a build directory. A busy lane waits for itself
    /// (not for the queue: it takes no other slot), and a lane past the maximum is refused.
    public func checkout(controller: UUID, ref: SnapshotRef, pin: Bool, pool: Int?, lane: Int?) async throws -> CheckoutLease {
        let ref = try validated(ref)
        let key = PoolKey(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey)
        let size = max(1, pool ?? poolSize)
        if let lane, !(0..<size).contains(lane) { throw SyncError.invalidLane(lane: lane, max: size) }
        let id = UUID()
        var queued = false
        // Leaving the queue by any path (cancelled, failed) must let the next waiter move up.
        defer {
            if queued {
                lock.withLock { queues[key]?.removeAll { $0 == id } }
                wake(key)
            }
        }
        while true {
            try Task.checkCancellation()
            let (claim, seen, dequeued) = lock.withLock { () -> (Claim, Int, Bool) in
                let wasQueued = queued
                let claim = claimSlot(key, ref, pin, size, id, lane: lane, queued: &queued)
                return (claim, generation[key, default: 0], wasQueued && !queued)
            }
            // The head took its slot: the next waiter may now be head of a pool with a slot free.
            if dequeued { wake(key) }
            switch claim {
            case .shared(let lease):
                touch(lease)
                return lease
            case .wait:
                try await waitForChange(key, since: seen)
            case .apply(let slot, let path):
                do {
                    try await GitRunner.offload { [self] in
                        applyHook?()
                        enforceFloorBeforeApply()
                        try apply(ref, at: path, controller: controller, exclusive: true)
                    }
                } catch {
                    lock.withLock {
                        leases[id] = nil
                        pools[key]?[slot]?.holders.remove(id)
                        pools[key]?[slot]?.ref = nil
                        pools[key]?[slot]?.ready = true
                        if pools[key]?[slot]?.holders.isEmpty == true { pools[key]?[slot]?.pinned = false }
                    }
                    wake(key)
                    throw error
                }
                lock.withLock {
                    pools[key]?[slot]?.ref = ref
                    pools[key]?[slot]?.ready = true
                    pools[key]?[slot]?.lastApplied = Date()
                }
                wake(key)
                let lease = CheckoutLease(id: id, path: path, slot: slot, ref: ref)
                touch(lease)
                return lease
            }
        }
    }

    private enum Claim { case shared(CheckoutLease), apply(slot: Int, path: URL), wait }

    /// Under `lock`. Decides what this request gets right now, and if it gets a slot, holds it.
    private func claimSlot(_ key: PoolKey, _ ref: SnapshotRef, _ pin: Bool, _ size: Int, _ id: UUID,
                           lane: Int?, queued: inout Bool) -> Claim {
        var slots = pools[key, default: [:]]
        defer { pools[key] = slots }
        if let lane {
            // Alone in its slot (`pinned` keeps sharers out) and never in the FIFO: a busy lane
            // is waited for by its own runs, and must not hold up the laneless ones behind it.
            guard slots[lane]?.holders.isEmpty ?? true else { return .wait }
            let slot = slots[lane] ?? Slot(path: slotPath(key, lane, ref.worktreeName))
            slot.path = slotPath(key, lane, ref.worktreeName)
            slot.holders = [id]
            slot.pinned = true
            slot.ready = false
            slot.ref = ref
            slots[lane] = slot
            leases[id] = (key, lane)
            return .apply(slot: lane, path: slot.path)
        }
        func dequeue() {
            if queued { queues[key]?.removeAll { $0 == id }; queued = false }
        }
        // A companion is part of what the run sees: a slot holding the same main commit with
        // another companion commit (or none) must not be joined, or the run reads stale code.
        if !pin, let (index, slot) = slots.first(where: {
            !$0.value.pinned && !$0.value.holders.isEmpty && $0.value.ref?.commit == ref.commit
                && $0.value.ref.map(Self.companionKey) == Self.companionKey(ref)
        }) {
            // Joining while the first holder is still applying would hand out a half-written tree.
            guard slot.ready else { return .wait }
            // A share takes no slot, so it never waits its turn behind slot-takers.
            dequeue()
            slot.holders.insert(id)
            leases[id] = (key, index)
            return .shared(CheckoutLease(id: id, path: slot.path, slot: index, ref: ref))
        }
        let free = (0..<size).filter { slots[$0]?.holders.isEmpty ?? true }
        let queue = queues[key, default: []]
        guard queue.isEmpty || queue.first == id,
              let index = free.first(where: { slots[$0]?.ref?.commit == ref.commit }) ?? free.first else {
            if !queued { queues[key, default: []].append(id); queued = true }
            return .wait
        }
        dequeue()
        let slot = slots[index] ?? Slot(path: slotPath(key, index, ref.worktreeName))
        slot.path = slotPath(key, index, ref.worktreeName)
        slot.holders = [id]
        slot.pinned = pin
        slot.ready = false
        slot.ref = ref
        slots[index] = slot
        leases[id] = (key, index)
        return .apply(slot: index, path: slot.path)
    }

    /// Suspends until the pool for `key` changes. `since` closes the lost-wakeup window: a
    /// release between the claim and this registration bumps the generation, so we return
    /// at once instead of sleeping on a slot that is already free.
    private func waitForChange(_ key: PoolKey, since: Int) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if generation[key, default: 0] != since || Task.isCancelled { return true }
                    waiters[key, default: []].append(Waiter(id: id, cont: cont))
                    return false
                }
                if resumeNow { cont.resume() }
            }
        } onCancel: {
            let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let i = waiters[key]?.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters[key]?.remove(at: i).cont
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    private func wake(_ key: PoolKey) {
        let woken = lock.withLock { () -> [Waiter] in
            generation[key, default: 0] += 1
            return waiters.removeValue(forKey: key) ?? []
        }
        woken.forEach { $0.cont.resume() }
    }

    /// `checkout --force --detach` then `clean -fd`, never `-x`: non-ignored files now match
    /// the snapshot exactly, while ignored build output (DerivedData, `node_modules`, `.build`)
    /// stays, so builds are incremental. Unchanged files keep their mtimes because git only
    /// rewrites what differs. Then the tree is verified (§4.4.3) before anything can run.
    ///
    /// "Ignored" means what the controller ignores: the excludes its snapshot carries
    /// (`SnapshotMessage`) are written into this slot's admin dir and given to `clean`.
    ///
    /// `exclusive` (no other holder of the slot) permits recovery. A git SIGKILLed mid-checkout
    /// (our own timeout escalation, an OOM kill, power loss) leaves `index.lock` and possibly
    /// `locked` behind, and every later run on the slot would fail on them forever. With nobody
    /// else in the slot they can only be stale, so they are removed; and if any step of the
    /// in-place apply still fails (checkout, excludes, clean, or the tree check), the slot is
    /// rebuilt from scratch and the whole apply runs once more, rather than left wedged. A real
    /// tree mismatch fails again after the rebuild and is reported as such. With a sharer (an
    /// `exec` beside a service) its git may be live, so nothing is touched.
    ///
    /// Submodules are placed after the superproject's tree is verified, and outside its
    /// rebuild-and-retry: a submodule that cannot be fetched (a URL the host cannot reach) would
    /// fail the same way after a rebuild, having paid for the fetch attempt twice.
    ///
    /// And outside the store lock. That lock serializes every sync, apply, gc and prune of the
    /// repo; a submodule fetch can take minutes (a big repository, a slow remote), and held
    /// there it stalled every other agent syncing the same repo. The slot is still ours (leased,
    /// not `ready`, so nobody joins it half placed) and each cache has its own lock.
    ///
    /// Companion repos are placed last, the same way: each is its own store's worktree under
    /// its own lock, and one that cannot be placed would fail again after a rebuild of the main
    /// tree. An in-tree companion is the one thing the main tree must know *before* its `clean`,
    /// as an exclude (`inTreeExcludes`).
    private func apply(_ ref: SnapshotRef, at path: URL, controller: UUID, exclusive: Bool) throws {
        let store = storeURL(controller: controller, repoRoot: ref.repoRoot)
        let plan = try companionPlan(ref)
        try withStore(store) {
            try applyTree(ref, at: path, store: store, exclusive: exclusive, extraExcludes: Self.inTreeExcludes(plan))
        }
        try placeSubmodules(ref, in: path, controller: controller)
        try placeCompanions(plan, in: path, controller: controller, exclusive: exclusive)
    }

    func applyTree(_ ref: SnapshotRef, at path: URL, store: URL, exclusive: Bool, extraExcludes: [String] = [],
                   companion: Bool = false) throws {
        let fm = FileManager.default
        if let admin = Self.adminDir(path), fm.fileExists(atPath: admin.path) {
            if exclusive {
                try? fm.removeItem(at: admin.appendingPathComponent("index.lock"))
                try? fm.removeItem(at: admin.appendingPathComponent("locked"))
            }
            do {
                // A run that touched a file without changing it (a formatter, `touch`) leaves it
                // stat-dirty, and `checkout --force` rewrites stat-dirty files, bumping the mtime
                // and forcing a rebuild. Refreshing first re-hashes those and finds them clean.
                try git.run(["update-index", "-q", "--refresh"], in: path, accept: [0, 1])
                try git.run(["checkout", "-q", "--force", "--detach", ref.commit], in: path, timeout: GitRunner.longTimeout)
                try finish(ref, at: path, extraExcludes: extraExcludes, companion: companion)
                return
            } catch {
                if !exclusive { throw error }
            }
        }
        // No usable worktree: a leftover from a prune, a crash mid-add, or an apply that failed
        // for a reason no lock removal fixed. The delete must succeed or throw: a leftover the
        // run made undeletable (`removeTree`) would otherwise fail this `worktree add` with
        // "already exists", and every run after it the same way.
        try fm.removeTree(at: path)
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git.run(["worktree", "prune"], in: store)
        try git.run(["worktree", "add", "-q", "--detach", "--force", path.path, ref.commit], in: store,
                    timeout: GitRunner.longTimeout)
        try finish(ref, at: path, extraExcludes: extraExcludes, companion: companion)
    }

    /// The steps after the checkout: the controller's excludes into the admin dir, `clean`
    /// with them, then the tree check (§4.4.3) before anything can run. `extraExcludes` are
    /// the host's own (the in-tree companions), which the controller's message cannot know.
    private func finish(_ ref: SnapshotRef, at path: URL, extraExcludes: [String], companion: Bool) throws {
        guard let admin = Self.adminDir(path) else { throw SyncError.noCheckout }
        // Written with the excludes, in the same step the worktree is made or moved, so a
        // companion is never seen without it (`worktreeNames`).
        if companion { try Data().write(to: admin.appendingPathComponent(Self.companionMark)) }
        let message = try git.text(["log", "-1", "--format=%B", ref.commit], in: path)
        let excludes = admin.appendingPathComponent("flightdeck-excludes")
        try Data((SnapshotMessage.excludes(in: message) + extraExcludes).map { $0 + "\n" }.joined().utf8).write(to: excludes)
        try git.run(Self.ignoring(excludes) + ["clean", "-fdq"], in: path, timeout: GitRunner.longTimeout)
        let actual = try git.text(["rev-parse", "HEAD^{tree}"], in: path)
        guard actual == ref.tree else { throw SyncError.treeMismatch(expected: ref.tree, actual: actual) }
    }

    /// A worktree's admin dir, from its `.git` file (`gitdir: …`), read without git so that it
    /// still works on a slot whose git state is broken.
    static func adminDir(_ path: URL) -> URL? {
        guard let text = try? String(contentsOf: path.appendingPathComponent(".git"), encoding: .utf8),
              text.hasPrefix("gitdir: ") else { return nil }
        let dir = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.hasPrefix("/") ? URL(fileURLWithPath: dir) : path.appendingPathComponent(dir)
    }

    /// Config for the commands that decide what is ignored (`clean`, the result's `add`): the
    /// controller's excludes, and no host-wide attributes file.
    static func ignoring(_ excludes: URL) -> [String] {
        ["-c", "core.excludesFile=\(excludes.path)", "-c", "core.attributesFile=/dev/null"]
    }

    /// For `exec`: the worktree's most recently applied checkout, as it stands, with no apply.
    /// Shares with whoever holds it, a service included, because inspecting is the point.
    public func existingCheckout(controller: UUID, repoRoot: String, wtKey: String) async throws -> CheckoutLease {
        let key = PoolKey(controller: controller, repoRoot: try SyncName.objectID(repoRoot), wtKey: try SyncName.validate(wtKey))
        let id = UUID()
        if let lease = lock.withLock({ joinExisting(key, id) }) { touch(lease); return lease }

        // Nothing in memory (a fresh hostd): rediscover the checkouts from disk.
        let found = try await GitRunner.offload { [self] () -> [(Int, URL, SnapshotRef, Date)] in
            let fm = FileManager.default
            let dirs = (try? fm.contentsOfDirectory(atPath: checkoutsDir(key).path)) ?? []
            return dirs.compactMap { dir -> (Int, URL, SnapshotRef, Date)? in
                guard dir.hasPrefix(key.wtKey + "-"), let slot = Int(dir.dropFirst(key.wtKey.count + 1)),
                      let name = Self.worktreeNames(in: checkoutsDir(key).appendingPathComponent(dir),
                                                    store: storeURL(controller: key.controller, repoRoot: key.repoRoot)).first
                else { return nil }
                let path = slotPath(key, slot, name)
                guard let commit = try? git.text(["rev-parse", "HEAD"], in: path),
                      let tree = try? git.text(["rev-parse", "HEAD^{tree}"], in: path) else { return nil }
                // Every apply rewrites the slot's index, so its mtime is "last applied".
                let applied = Self.adminDir(path).flatMap {
                    (try? fm.attributesOfItem(atPath: $0.appendingPathComponent("index").path))?[.modificationDate] as? Date
                } ?? .distantPast
                return (slot, path, SnapshotRef(repoRoot: key.repoRoot, wtKey: key.wtKey, worktreeName: name, commit: commit, tree: tree), applied)
            }
        }
        let lease = try lock.withLock { () -> CheckoutLease in
            if let lease = joinExisting(key, id) { return lease }
            // A slot this hostd is applying into right now is on disk too, half written; it
            // becomes ready (and joinable above) once its apply is done.
            let settled = found.filter { pools[key]?[$0.0]?.ready != false }
            guard let (index, path, ref, applied) = settled.max(by: { $0.3 < $1.3 }) else { throw SyncError.noCheckout }
            let slot = pools[key]?[index] ?? Slot(path: path)
            slot.ref = ref
            slot.ready = true
            slot.lastApplied = applied
            slot.holders.insert(id)
            pools[key, default: [:]][index] = slot
            leases[id] = (key, index)
            return CheckoutLease(id: id, path: path, slot: index, ref: ref)
        }
        touch(lease)
        return lease
    }

    /// Under `lock`.
    private func joinExisting(_ key: PoolKey, _ id: UUID) -> CheckoutLease? {
        guard let (index, slot) = pools[key]?.filter({ $0.value.ready && $0.value.ref != nil })
            .max(by: { $0.value.lastApplied < $1.value.lastApplied }), let ref = slot.ref else { return nil }
        slot.holders.insert(id)
        leases[id] = (key, index)
        return CheckoutLease(id: id, path: slot.path, slot: index, ref: ref)
    }

    /// `service.sync`: applies `ref` in place to the lease's own slot.
    public func reapply(_ lease: CheckoutLease, ref: SnapshotRef) async throws -> CheckoutLease {
        let ref = try validated(ref)
        guard let (key, index, alone) = lock.withLock({ () -> (PoolKey, Int, Bool)? in
            guard let (key, index) = leases[lease.id] else { return nil }
            return (key, index, pools[key]?[index]?.holders == [lease.id])
        }) else { throw SyncError.noCheckout }
        try await GitRunner.offload { [self] in try apply(ref, at: lease.path, controller: key.controller, exclusive: alone) }
        touch(lease)
        lock.withLock {
            pools[key]?[index]?.ref = ref
            pools[key]?[index]?.lastApplied = Date()
        }
        return CheckoutLease(id: lease.id, path: lease.path, slot: lease.slot, ref: ref)
    }

    /// Releases one holder of the lease's slot; the slot is free once its last holder is gone.
    /// Releasing twice, or a lease this store never issued, does nothing.
    ///
    /// The slot's marker is stamped while the lease still holds it, so by the time `gc` can see
    /// the slot free, the marker already says it was used just now.
    public func release(_ lease: CheckoutLease) async {
        if lock.withLock({ leases[lease.id] != nil }) { touch(lease) }
        let key = lock.withLock { () -> PoolKey? in
            guard let (key, index) = leases.removeValue(forKey: lease.id), let slot = pools[key]?[index] else { return nil }
            slot.holders.remove(lease.id)
            if slot.holders.isEmpty { slot.pinned = false }
            return key
        }
        if let key { wake(key) }
    }

    // MARK: - Results (§4.5)

    /// Stages the checkout's non-ignored changes (ignored as the controller ignores them) in a
    /// temporary index and commits them as a child of the snapshot. Must run after the command
    /// exits and *before* the slot is released: the next run's apply cleans the slot. A run
    /// that changed nothing records that too, so `resultBundle` can tell it from a lost result.
    public func resultCommit(lease: CheckoutLease, runID: String) async throws -> String? {
        let runID = try SyncName.validate(runID)
        return try await GitRunner.offload { [self, git] () -> String? in
            let store = URL(fileURLWithPath: try git.text(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: lease.path))
            let index = try TempIndex(git: git, top: lease.path, dir: FileManager.default.temporaryDirectory, seed: lease.ref.commit)
            defer { index.remove() }
            let ignoring = Self.adminDir(lease.path).map { Self.ignoring($0.appendingPathComponent("flightdeck-excludes")) } ?? []
            let pathspecs = try resultPathspecs(snapshot: lease.ref.commit, in: lease.path)
            try git.run(ignoring + ["add", "-A"] + pathspecs, in: lease.path, env: index.env)
            let tree = try git.text(["write-tree"], in: lease.path, env: index.env)
            guard tree != lease.ref.tree else {
                let marks = store.appendingPathComponent("fd-results")
                try FileManager.default.createDirectory(at: marks, withIntermediateDirectories: true)
                try Data("none\n".utf8).write(to: marks.appendingPathComponent(runID))
                return nil
            }
            let commit = try git.text(["commit-tree", tree, "-p", lease.ref.commit, "-m", "flightdeck result \(runID)"], in: lease.path)
            try git.run(["update-ref", "refs/fd/results/\(runID)", commit], in: lease.path)
            return commit
        }
    }

    /// A bundle of the one result commit (its parent, the snapshot, is the controller's), as a
    /// fresh temporary file the caller streams and deletes. Bundling changes nothing: a transfer
    /// that drops can simply ask again, until `ackResult` or the TTL. nil when the run changed
    /// nothing; `SyncError.resultExpired` when the result is unknown, acked or past its TTL.
    public func resultBundle(controller: UUID, repoRoot: String, runID: String) async throws -> URL? {
        let store = storeURL(controller: controller, repoRoot: try SyncName.objectID(repoRoot))
        let runID = try SyncName.validate(runID)
        return try await GitRunner.offload { [git] () -> URL? in
            let fm = FileManager.default
            guard fm.fileExists(atPath: store.path) else { throw SyncError.resultExpired }
            guard let commit = try? git.text(["rev-parse", "-q", "--verify", "refs/fd/results/\(runID)"], in: store) else {
                if fm.fileExists(atPath: store.appendingPathComponent("fd-results/\(runID)").path) { return nil }
                throw SyncError.resultExpired
            }
            let out = fm.temporaryDirectory.appendingPathComponent("fd-\(UUID().uuidString).bundle")
            try git.run(["bundle", "create", "-q", out.path, "refs/fd/results/\(runID)", "--not", "\(commit)^"], in: store,
                        timeout: GitRunner.longTimeout)
            return out
        }
    }

    /// The controller has fetched and stored the result: drop it now rather than at the TTL.
    /// Idempotent, so a retried ack is harmless.
    public func ackResult(controller: UUID, repoRoot: String, runID: String) async throws {
        let store = storeURL(controller: controller, repoRoot: try SyncName.objectID(repoRoot))
        let runID = try SyncName.validate(runID)
        try await GitRunner.offload { [self] in
            guard FileManager.default.fileExists(atPath: store.path) else { return }
            try withStore(store) {
                if (try? git.text(["rev-parse", "-q", "--verify", "refs/fd/results/\(runID)"], in: store)) != nil {
                    try git.run(["update-ref", "-d", "refs/fd/results/\(runID)"], in: store)
                }
                try? FileManager.default.removeItem(at: store.appendingPathComponent("fd-results/\(runID)"))
            }
        }
    }


    // MARK: - Artifacts (§4.5)

    /// Tars every untracked path in the checkout that a glob matches into
    /// `runs/<runID>/artifacts.tar`, at exit and before the slot is released (the next run's
    /// `clean` would otherwise get there first). A glob matching a directory takes its
    /// contents, so `**/*.xcresult` ships the bundle. nil when nothing matched.
    ///
    /// A glob that matches a *tracked* path throws: tracked files come back through the
    /// three-way-merged patch, and a tar would overwrite the user's concurrent edits instead.
    /// Preflight refuses this earlier (§7 step 3); this is the backstop.
    public func captureArtifacts(lease: CheckoutLease, runID: String, globs: [String]) async throws -> URL? {
        let runID = try SyncName.validate(runID)
        let out = root.appendingPathComponent("runs/\(runID)/artifacts.tar")
        return try await GitRunner.offload { [git] () -> URL? in
            guard !globs.isEmpty else { return nil }
            let tracked = try git.fields(["ls-files", "-z"], in: lease.path)
            for glob in globs {
                if let hit = tracked.first(where: { ArtifactGlob.matches(glob, $0) }) {
                    throw SyncError.artifactTracked(glob: glob, path: hit)
                }
            }
            let untracked = try git.fields(["ls-files", "-z", "--others"], in: lease.path)
            let picked = untracked.filter { path in globs.contains { ArtifactGlob.matches($0, path) } }.sorted()
            guard !picked.isEmpty else { return nil }

            let fm = FileManager.default
            try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            let list = fm.temporaryDirectory.appendingPathComponent("fd-\(UUID().uuidString).list")
            try Data(picked.joined(separator: "\0").utf8 + [0]).write(to: list)
            defer { try? fm.removeItem(at: list) }
            try ArtifactGlob.tar(["-cf", out.path, "-C", lease.path.path, "--null", "-T", list.path])
            return out
        }
    }

    public func storedArtifacts(runID: String) -> URL? {
        guard let runID = try? SyncName.validate(runID) else { return nil }
        let url = root.appendingPathComponent("runs/\(runID)/artifacts.tar")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// How many checkouts wait for a slot of this worktree (tests, and a queued run's position).
    func queueLength(controller: UUID, repoRoot: String, wtKey: String) -> Int {
        lock.withLock { queues[PoolKey(controller: controller, repoRoot: repoRoot, wtKey: wtKey)]?.count ?? 0 }
    }

    // MARK: - Growth (§4.7)

    /// One row per checked-out worktree (the sum of its slots, build output included) plus one
    /// per store with an empty `worktreeName` for the shared object store.
    ///
    /// The figure is a walk that stats every file of every checkout, and its cost is the file
    /// count: on the jeeves hostd, 60 GB of build output, it ran for minutes while the CLI
    /// waited (the controller allows an hour). So it is bounded. The walk runs on a global
    /// queue, one per controller at a time (asking again joins it: a second walk on a struggling
    /// disk only slows the first), and `usage` waits for it up to `usageBudget`. Past that it
    /// answers with the rows of the last walk that finished, or, before any has, with every row
    /// at what has been counted so far (lower bounds; the wire has no field to say so). The
    /// walk carries on and its rows answer the next ask.
    public func usage(controller: UUID) async throws -> [WorkspaceUsage] {
        let (walk, budget, start) = lock.withLock { () -> (UsageWalk, TimeInterval, Bool) in
            if let running = usageWalks[controller] { return (running, _usageBudget, false) }
            let walk = UsageWalk()
            usageWalks[controller] = walk
            return (walk, _usageBudget, true)
        }
        if start {
            DispatchQueue.global().async { [self] in
                let rows = measureUsage(controller: controller, into: walk)
                lock.withLock {
                    usageCache[controller] = rows
                    usageWalks[controller] = nil
                }
                walk.finish(rows)
            }
        }
        if let rows = try await GitRunner.offload({ walk.wait(budget) }) { return rows }
        return lock.withLock { usageCache[controller] } ?? walk.partial
    }

    /// The walk itself. Every row is posted first, at zero, so an answer given mid-walk still
    /// names every checkout; each is filled in as its directories are summed.
    private func measureUsage(controller: UUID, into walk: UsageWalk) -> [WorkspaceUsage] {
        let base = root.appendingPathComponent("workspaces/\(controller.uuidString)")
        let caches = submoduleCaches(controller: controller)
        let hook = usageWalkHook
        let fm = FileManager.default
        var targets: [(repoRoot: String, name: String, dirs: [URL])] = []
        for repoRoot in ((try? fm.contentsOfDirectory(atPath: base.path)) ?? []).sorted() {
            let repo = base.appendingPathComponent(repoRoot)
            targets.append((repoRoot, "", [repo.appendingPathComponent("store.git")]))
            var byName: [String: [URL]] = [:]
            let checkouts = repo.appendingPathComponent("checkouts")
            for slot in (try? fm.contentsOfDirectory(atPath: checkouts.path)) ?? [] {
                let slotDir = checkouts.appendingPathComponent(slot)
                let entries = Self.slotEntries(in: slotDir)
                // Whatever else the slot directory holds is a companion placed beside the
                // worktree, and its bytes are this slot's cost: counted under the main
                // worktree, never a row of its own. A slot with no worktree of this store (a
                // broken one) keeps the old report, every entry by name.
                if let main = Self.worktreeNames(in: slotDir, store: repo.appendingPathComponent("store.git")).first {
                    byName[main, default: []] += entries.map { slotDir.appendingPathComponent($0) }
                } else {
                    for name in entries { byName[name, default: []].append(slotDir.appendingPathComponent(name)) }
                }
            }
            targets += byName.sorted { $0.key < $1.key }.map { (repoRoot, $0.key, $0.value) }
        }
        // The submodule caches, one row each under the repo column `submodules` (never a
        // root commit, so no row is mistaken for a repo's): a submodule fetched in full can
        // be gigabytes, and they sit outside `workspaces/`.
        for name in ((try? fm.contentsOfDirectory(atPath: caches.path)) ?? []).sorted() {
            targets.append(("submodules", name, [caches.appendingPathComponent(name)]))
        }
        var rows = targets.map { WorkspaceUsage(repoRoot: $0.repoRoot, worktreeName: $0.name, bytes: 0) }
        walk.progress(rows)
        for (i, target) in targets.enumerated() {
            var sum: Int64 = 0
            for dir in target.dirs {
                hook?(dir)
                sum += Self.bytes(dir)
            }
            rows[i] = WorkspaceUsage(repoRoot: target.repoRoot, worktreeName: target.name, bytes: sum)
            walk.progress(rows)
        }
        return rows
    }

    /// One controller's usage walk, as the `usage` calls waiting on it see it.
    private final class UsageWalk: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [WorkspaceUsage] = []
        private var finished: [WorkspaceUsage]?
        private let done = DispatchSemaphore(value: 0)

        func progress(_ rows: [WorkspaceUsage]) { lock.withLock { self.rows = rows } }

        func finish(_ rows: [WorkspaceUsage]) {
            lock.withLock { self.rows = rows; finished = rows }
            done.signal()
        }

        /// The finished rows, or nil if the walk is still going after `seconds`. Blocks a
        /// dispatch thread (callers are inside `offload`), and passes the signal on, so every
        /// waiter wakes.
        func wait(_ seconds: TimeInterval) -> [WorkspaceUsage]? {
            guard done.wait(timeout: .now() + seconds) == .success else { return nil }
            done.signal()
            return lock.withLock { finished }
        }

        /// Every row, each at what has been counted so far.
        var partial: [WorkspaceUsage] { lock.withLock { rows } }
    }

    /// Deletes the checkouts (and with them their build output) for one repo, or for all of
    /// this controller's repos. The object store stays, so the next sync is still a delta.
    /// Refuses while any of those slots is held: deleting a running build's tree under it
    /// would surface as baffling compiler errors, not as a prune.
    public func prune(controller: UUID, repoRoot: String?) async throws {
        let base = root.appendingPathComponent("workspaces/\(controller.uuidString)")
        let only = try repoRoot.map { try SyncName.objectID($0) }
        try lock.withLock {
            let keys = pools.keys.filter { $0.controller == controller && (only == nil || $0.repoRoot == only) }
            if keys.contains(where: { pools[$0]?.values.contains { !$0.holders.isEmpty } ?? false }) { throw SyncError.runActive }
            keys.forEach { pools[$0] = nil }
        }
        try await GitRunner.offload { [self] in
            let fm = FileManager.default
            let repos = only.map { [$0] } ?? ((try? fm.contentsOfDirectory(atPath: base.path)) ?? [])
            for repoRoot in repos {
                let repo = base.appendingPathComponent(repoRoot)
                let store = repo.appendingPathComponent("store.git")
                try withStore(store) {
                    try? fm.removeTree(at: repo.appendingPathComponent("checkouts"))
                    if fm.fileExists(atPath: store.path) { try git.run(["worktree", "prune"], in: store) }
                }
            }
            try pruneUnusedSubmoduleCaches(controller: controller)
        }
    }

    /// Evicts idle checkouts, then expires results nobody acked within `resultTTL` (acked ones
    /// are already gone), prunes stale worktree records, and runs `git gc --auto` (§4.7). The
    /// host calls it hourly (`DelegationHost.standard`).
    ///
    /// Eviction runs first, and one store's failure no longer stops the rest: on a full disk
    /// git's own steps (`update-ref`, `gc --auto`) fail with ENOSPC, and when they ran first and
    /// threw, nothing was ever deleted and the disk stayed full. The first error is rethrown
    /// once every store has had its turn.
    public func gc(now: Date? = nil) async throws {
        let now = now ?? clock()
        let base = root.appendingPathComponent("workspaces")
        try await GitRunner.offload { [self] in
            let fm = FileManager.default
            reap(base, now: now)
            var failure: Error?
            for controller in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
                for repoRoot in (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent(controller).path)) ?? [] {
                    let store = base.appendingPathComponent("\(controller)/\(repoRoot)/store.git")
                    guard fm.fileExists(atPath: store.path) else { continue }
                    do { try withStore(store) { try collect(store, now: now) } } catch { failure = failure ?? error }
                }
            }
            if let failure { throw failure }
        }
    }

    // MARK: - Checkout retention (§4.7)

    /// The cheap half of `gc`, which hostd runs every few minutes: deletes each checkout idle
    /// past `checkoutIdleTTL`, then each repo with no checkout left that nobody has synced to or
    /// run for `snapshotTTL`. Never touches a checkout a run holds, nor a repo with one.
    /// Skips `gc`'s git work (`gc --auto`, result expiry), which is what an hourly cadence is for.
    public func reapIdle(now: Date? = nil) async {
        let now = now ?? clock()
        try? await GitRunner.offload { [self] in reap(root.appendingPathComponent("workspaces"), now: now) }
    }

    private func reap(_ base: URL, now: Date) {
        let evicted = evictCheckouts(base, now: now)
        for controller in evicted { try? pruneUnusedSubmoduleCaches(controller: controller) }
        pruneStaleRepos(base, now: now)
    }

    /// Deletes a repo directory (object store, snapshots, results and all) once nothing in it
    /// has been used for `snapshotTTL` and no checkout of it is left or leased. Under the
    /// store's lock, the lock `receive` and every apply take, and judged again inside it, so a
    /// sync that lands meanwhile (it stamps the repo first) keeps the repo.
    private func pruneStaleRepos(_ base: URL, now: Date) {
        let fm = FileManager.default
        for controller in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            guard let id = UUID(uuidString: controller) else { continue }
            for repoRoot in (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent(controller).path)) ?? [] {
                let repo = base.appendingPathComponent("\(controller)/\(repoRoot)")
                let store = repo.appendingPathComponent("store.git")
                guard fm.fileExists(atPath: store.path) else { continue }
                func stale() -> Bool {
                    let held = lock.withLock {
                        pools.contains { $0.key.controller == id && $0.key.repoRoot == repoRoot && $0.value.values.contains { !$0.holders.isEmpty } }
                    }
                    let slots = (try? fm.contentsOfDirectory(atPath: repo.appendingPathComponent("checkouts").path)) ?? []
                    return !held && slots.isEmpty && now.timeIntervalSince(repoLastUsed(repo)) > snapshotTTL
                }
                guard stale() else { continue }
                try? withStore(store) {
                    guard stale() else { return }
                    try? fm.removeTree(at: repo)
                }
                lock.withLock { pools = pools.filter { !($0.key.controller == id && $0.key.repoRoot == repoRoot) } }
            }
        }
    }

    /// The repo marker's time; without one (a repo older than markers) the store's mtime,
    /// written into a marker so later passes read that.
    private func repoLastUsed(_ repo: URL) -> Date {
        let marker = repo.appendingPathComponent(Self.lastUsedMarker)
        if let text = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
           let seconds = TimeInterval(text) { return Date(timeIntervalSince1970: seconds) }
        let when = ((try? FileManager.default.attributesOfItem(atPath: repo.appendingPathComponent("store.git").path))?[.modificationDate] as? Date) ?? .distantPast
        try? Data("\(when.timeIntervalSince1970)\n".utf8).write(to: marker)
        return when
    }

    /// Each slot directory's record of its last use, beside its worktree. Not the directory's
    /// mtime: a build writing into the checkout would keep a slot nobody leases alive forever.
    static let lastUsedMarker = ".fd-last-used"

    /// The `max(15%, 10 GiB)` floor of free space on the state root's volume. Below it `gc`
    /// evicts unleased slots oldest first, idle or not.
    static func highWaterMark(total: Int64) -> Int64 { max(total / 100 * 15, 10 << 30) }

    /// What the slot directory holds beyond its markers: the main worktree, and any companion
    /// placed beside it.
    static func slotEntries(in slotDir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: slotDir.path)) ?? [])
            .filter { $0 != lastUsedMarker && $0 != companionRecord }
    }

    /// The main worktree's directory in a slot directory. A sibling companion lives there too,
    /// so the name cannot say which is which (`jsengine` is as good a directory name as the
    /// worktree's): the `.git` file does. The main worktree's `gitdir:` points into this
    /// repo's own store, and a companion's into its own repo's, with one exception that the
    /// store cannot tell apart: a companion that is another clone of the same repo shares the
    /// store. So a companion's admin dir also carries `companionMark`, and is never the main.
    static func worktreeNames(in slotDir: URL, store: URL) -> [String] {
        let own = store.resolvingSymlinksInPath().path + "/worktrees/"
        return slotEntries(in: slotDir).filter { name in
            guard let admin = adminDir(slotDir.appendingPathComponent(name)) else { return false }
            return admin.resolvingSymlinksInPath().path.hasPrefix(own)
                && !FileManager.default.fileExists(atPath: admin.appendingPathComponent(companionMark).path)
        }
    }

    /// A file in a companion worktree's admin dir (which `git worktree prune` removes with it).
    static let companionMark = "fd-companion"

    /// The slot directory's record of the companions placed in it (`placeCompanions`).
    static let companionRecord = ".fd-companions"

    /// Stamps the lease's slot as used now. Best effort: on a full disk the write fails (or
    /// truncates the marker, which `lastUsed` then reads by its mtime, also now), and the live
    /// lease is what protects the slot meanwhile, never the marker.
    private func touch(_ lease: CheckoutLease) {
        let marker = lease.path.deletingLastPathComponent().appendingPathComponent(Self.lastUsedMarker)
        try? Data("\(clock().timeIntervalSince1970)\n".utf8).write(to: marker)
        // `<repo>/checkouts/<wt-key>-<slot>/<worktree>/` -> `<repo>/`
        stampRepo(lease.path.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    }

    /// The repo directory's own record of its last sync or lease, for the snapshot TTL.
    private func stampRepo(_ repo: URL) {
        try? Data("\(clock().timeIntervalSince1970)\n".utf8).write(to: repo.appendingPathComponent(Self.lastUsedMarker))
    }

    /// When the slot was last leased or released: the time its marker holds, or the marker's
    /// mtime if that does not parse (a write truncated by a full disk).
    ///
    /// A slot with no marker was checked out before markers existed. It falls back to its last
    /// apply, the mtime of its worktree's index (every apply rewrites it, as `existingCheckout`
    /// relies on), then to the slot directory's own mtime; that time is written into a marker,
    /// so the fallback is taken once per slot and later passes read the marker.
    private func lastUsed(_ slotDir: URL, store: URL) -> Date {
        let fm = FileManager.default
        let marker = slotDir.appendingPathComponent(Self.lastUsedMarker)
        func mtime(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        if let data = fm.contents(atPath: marker.path) {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let seconds = TimeInterval(text) { return Date(timeIntervalSince1970: seconds) }
            if let stamped = mtime(marker) { return stamped }
        }
        let applied = Self.worktreeNames(in: slotDir, store: store)
            .compactMap { Self.adminDir(slotDir.appendingPathComponent($0)) }
            .compactMap { mtime($0.appendingPathComponent("index")) }.max()
        let when = applied ?? mtime(slotDir) ?? .distantPast
        try? Data("\(when.timeIntervalSince1970)\n".utf8).write(to: marker)
        return when
    }

    private struct SlotDir {
        let key: PoolKey
        let index: Int
        let dir: URL
        let store: URL
        let lastUsed: Date
    }

    /// Every slot directory on disk, of every controller and repo, with its last use.
    private func slotDirs(_ base: URL) -> [SlotDir] {
        let fm = FileManager.default
        var found: [SlotDir] = []
        for controller in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            guard let id = UUID(uuidString: controller) else { continue }
            for repoRoot in (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent(controller).path)) ?? [] {
                let repo = base.appendingPathComponent("\(controller)/\(repoRoot)")
                let checkouts = repo.appendingPathComponent("checkouts")
                for name in (try? fm.contentsOfDirectory(atPath: checkouts.path)) ?? [] {
                    // `<wt-key>-<slot>`: a wt-key may itself contain `-`, the slot never does.
                    guard let dash = name.lastIndex(of: "-"), dash != name.startIndex,
                          let index = Int(name[name.index(after: dash)...]) else { continue }
                    let dir = checkouts.appendingPathComponent(name, isDirectory: true)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    found.append(SlotDir(key: PoolKey(controller: id, repoRoot: repoRoot, wtKey: String(name[..<dash])),
                                         index: index, dir: dir, store: repo.appendingPathComponent("store.git"),
                                         lastUsed: lastUsed(dir, store: repo.appendingPathComponent("store.git"))))
                }
            }
        }
        return found
    }

    /// Idle eviction, then the high-water mark. Never adds scheduling of its own: it is `gc`'s.
    @discardableResult
    private func evictCheckouts(_ base: URL, now: Date) -> Set<UUID> {
        let all = slotDirs(base)
        let cutoff = now.addingTimeInterval(-checkoutIdleTTL)
        var kept: [SlotDir] = []
        for slot in all.sorted(by: { $0.lastUsed < $1.lastUsed }) {
            if slot.lastUsed < cutoff, evict(slot) { continue }
            kept.append(slot)
        }
        evictToFloor(kept)
        let remaining = Set(slotDirs(base).map(\.dir.path))
        return Set(all.filter { !remaining.contains($0.dir.path) }.map(\.key.controller))
    }

    /// Unleased slots, oldest first, until the volume is back above the high-water mark.
    private func evictToFloor(_ slots: [SlotDir]) {
        guard var space = freeSpace(root) else { return }
        let mark = Self.highWaterMark(total: space.total)
        for slot in slots where space.available < mark {
            guard evict(slot) else { continue }
            guard let next = freeSpace(root) else { return }
            space = next
        }
    }

    /// The high-water mark, checked before a sync writes a tree rather than only by the hourly
    /// `gc`. On 2026-10-27 jeeves's checkouts filled its 98 GB volume between two gc passes'
    /// worth of syncs and every testq sync then failed with "no space". Cheap when there is
    /// room: one `statfs`, and the slot walk only below the mark. The slot being applied is
    /// leased by then, so `evict` passes over it.
    private func enforceFloorBeforeApply() {
        guard let space = freeSpace(root), space.available < Self.highWaterMark(total: space.total) else { return }
        evictToFloor(slotDirs(root.appendingPathComponent("workspaces")).sorted { $0.lastUsed < $1.lastUsed })
    }

    /// Deletes one slot directory the way `prune` does (the directory, then `git worktree
    /// prune` in its store), unless it is leased. Returns whether it was deleted.
    ///
    /// The lease check is made under `lock`, the lock `checkout`, `existingCheckout` and
    /// `release` take, and an unleased slot is reserved there in the same hold: gc becomes its
    /// holder, not `ready`. A checkout arriving meanwhile sees it held and takes another slot
    /// or waits (`claimSlot`), a sharer waits for `ready`, and `existingCheckout` skips it, so
    /// no run can start in a tree being deleted. The reservation ends with the slot forgotten
    /// and the pool woken, and the next run there rebuilds it from the store.
    ///
    /// The directory is deleted outside the store lock: the reservation already keeps every
    /// apply out of this slot, and deleting gigabytes of build output under that lock would
    /// stall every sync of the repo. Only the `worktree prune` takes it.
    private func evict(_ slot: SlotDir) -> Bool {
        evictionHook?(slot.dir)
        let gcID = UUID()
        let created = lock.withLock { () -> Bool? in
            if let held = pools[slot.key]?[slot.index] {
                guard held.holders.isEmpty, held.ready else { return nil }
                held.holders = [gcID]
                held.ready = false
                return false
            }
            let reserved = Slot(path: slot.dir)
            reserved.holders = [gcID]
            reserved.ready = false
            pools[slot.key, default: [:]][slot.index] = reserved
            return true
        }
        guard let created else { return false }
        // Used between the pick and the reservation (a whole run came and went): not idle. A
        // second of slack, because a time read back through the marker's text and `Date` can
        // differ from the one first read in its last bits.
        if lastUsed(slot.dir, store: slot.store).timeIntervalSince(slot.lastUsed) > 1 {
            lock.withLock {
                if created {
                    pools[slot.key]?[slot.index] = nil
                } else {
                    pools[slot.key]?[slot.index]?.holders.remove(gcID)
                    pools[slot.key]?[slot.index]?.ready = true
                }
            }
            wake(slot.key)
            return false
        }
        defer {
            lock.withLock { pools[slot.key]?[slot.index] = nil }
            wake(slot.key)
        }
        let fm = FileManager.default
        try? fm.removeTree(at: slot.dir)
        // Best effort, like the delete: a record left stale is pruned by the next apply's own
        // `worktree prune`, and one failure here must not stop the rest of the pass.
        if fm.fileExists(atPath: slot.store.path) {
            _ = try? withStore(slot.store) { try git.run(["worktree", "prune"], in: slot.store) }
        }
        return !fm.fileExists(atPath: slot.dir.path)
    }

    private func collect(_ store: URL, now: Date) throws {
        let fm = FileManager.default
        let rows = try git.text(["for-each-ref", "--format=%(refname:lstrip=3) %(committerdate:unix)", "refs/fd/results/"], in: store)
            .split(separator: "\n").compactMap { line -> (String, TimeInterval)? in
                let parts = line.split(separator: " ")
                guard parts.count == 2, let t = TimeInterval(parts[1]) else { return nil }
                return (String(parts[0]), t)
            }
        let expired = rows.filter { now.timeIntervalSince1970 - $0.1 > resultTTL }.map(\.0)
        if !expired.isEmpty {
            let script = expired.map { "delete refs/fd/results/\($0)\n" }.joined()
            try git.run(["update-ref", "--stdin"], in: store, input: Data(script.utf8))
        }
        let marks = store.appendingPathComponent("fd-results")
        for mark in (try? fm.contentsOfDirectory(atPath: marks.path)) ?? [] {
            let url = marks.appendingPathComponent(mark)
            let made = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
            if now.timeIntervalSince(made) > resultTTL { try? fm.removeItem(at: url) }
        }
        try git.run(["worktree", "prune"], in: store)
        try git.run(["gc", "--auto", "-q"], in: store)
    }

    // MARK: - Helpers

    private func validated(_ ref: SnapshotRef) throws -> SnapshotRef {
        _ = try SyncName.objectID(ref.repoRoot)
        _ = try SyncName.validate(ref.wtKey)
        _ = try SyncName.directory(ref.worktreeName)
        _ = try SyncName.objectID(ref.commit)
        _ = try SyncName.objectID(ref.tree)
        for pin in ref.companions {
            // A companion is a plain snapshot: it places nothing of its own, so a pin that
            // carries pins is not something this controller makes.
            guard pin.ref.companions.isEmpty else {
                throw SyncError.includeRepo(dest: pin.dest, reason: "a companion cannot have companions of its own")
            }
            _ = try validated(pin.ref)
        }
        try CompanionDest.validateSet(ref.companions.map(\.dest), worktreeName: ref.worktreeName)
        return ref
    }

    /// Serializes git work per store: `worktree add`, `fetch` and ref transactions on one bare
    /// repo would otherwise race on its lock files and fail one of two concurrent syncs.
    /// Blocks a dispatch thread, never the cooperative pool (every caller is inside `offload`).
    func withStore<T>(_ store: URL, _ body: () throws -> T) throws -> T {
        let storeLock = lock.withLock { () -> NSLock in
            if let l = storeLocks[store.path] { return l }
            let l = NSLock()
            storeLocks[store.path] = l
            return l
        }
        storeLock.lock()
        defer { storeLock.unlock() }
        return try body()
    }

    private func numbered(_ prefix: String, in store: URL) throws -> [Int] {
        try git.text(["for-each-ref", "--format=%(refname)", prefix], in: store)
            .split(separator: "\n").compactMap { Int($0.dropFirst(prefix.count)) }.sorted()
    }

    private static func bytes(_ dir: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    private struct PoolKey: Hashable {
        let controller: UUID
        let repoRoot: String
        let wtKey: String
    }

    private final class Slot {
        var path: URL
        var ref: SnapshotRef?
        var holders: Set<UUID> = []
        var pinned = false
        /// False while the first holder is applying; sharers wait for it.
        var ready = true
        var lastApplied = Date.distantPast
        init(path: URL) { self.path = path }
    }

    private struct Waiter {
        let id: UUID
        let cont: CheckedContinuation<Void, Error>
    }
}

public struct VolumeSpace: Sendable, Equatable {
    public var available: Int64
    public var total: Int64
    public init(available: Int64, total: Int64) {
        self.available = available
        self.total = total
    }
}

/// Fetch-glob matching (§4.5): `*`, `?` and `[…]` within one path segment, `**` across
/// segments. A glob matches a path if it matches the path itself or any of its leading
/// directories, so `**/*.xcresult` takes everything inside the bundle. git's own pathspec
/// globs cannot do the directory half, which is why this is hand-rolled.
enum ArtifactGlob {
    static func matches(_ glob: String, _ path: String) -> Bool {
        let g = glob.split(separator: "/").map(String.init)
        let p = path.split(separator: "/").map(String.init)
        return (1...max(1, p.count)).contains { match(g[...], p[..<$0]) }
    }

    private static func match(_ g: ArraySlice<String>, _ p: ArraySlice<String>) -> Bool {
        guard let head = g.first else { return p.isEmpty }
        if head == "**" {
            return (p.startIndex...p.endIndex).contains { match(g.dropFirst(), p[$0...]) }
        }
        guard let name = p.first, fnmatch(head, name, 0) == 0 else { return false }
        return match(g.dropFirst(), p.dropFirst())
    }

    /// `tar` from `PATH`: bsdtar on macOS, GNU tar on Linux; both accept `--null -T`.
    static func tar(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["tar"] + args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        try? err.fileHandleForReading.close()   // see GitRunner.run: Foundation never closes it
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw GitError.failed(args: ["tar"] + args, status: p.terminationStatus, stderr: String(decoding: stderr, as: UTF8.self))
        }
    }
}
