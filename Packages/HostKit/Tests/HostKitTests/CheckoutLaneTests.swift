import XCTest
@testable import HostKit

/// Checkout lanes and the idle reaper. A lane is a run's chosen slot (`--lane N` pins the
/// checkout `<wt-key>-N`), so the Quarry test queue can run several partitions of one
/// worktree at once, each in a build directory of its own. The per-worktree maximum is
/// raised to 10 and every checkout is a copy of the tree plus its build output, so the
/// reaper deletes a checkout nobody has used for `checkoutIdleTTL` and a whole repo nobody
/// has run for `snapshotTTL`.
final class CheckoutLaneTests: XCTestCase {
    let controller = UUID()
    let minute: TimeInterval = 60
    let hour: TimeInterval = 3600

    typealias Clock = CheckoutRetentionTests.Clock

    func makeStore(clock: Clock = Clock(Date()), poolSize: Int = 4, idle: TimeInterval = 30 * 60,
                   snapshots: TimeInterval = 24 * 3600) -> Workspace {
        Workspace(root: TempRepo.scratch(), poolSize: poolSize, checkoutIdleTTL: idle, snapshotTTL: snapshots,
                  clock: { clock.now }, freeSpace: CheckoutRetentionTests.plenty)
    }

    /// One repo whose every call to `snapshot` is a new commit of the same worktree.
    final class Worktree {
        let repo: TempRepo
        let store: Workspace
        let controller: UUID
        var n = 0
        init(_ store: Workspace, _ controller: UUID, tag: String = "") throws {
            repo = try TempRepo()
            repo.write(".gitignore", "build/\n")
            repo.write("a.txt", "\(tag)0\n")
            repo.write("tag.txt", tag)
            try repo.commitAll()
            self.store = store
            self.controller = controller
        }

        func snapshot() async throws -> SnapshotRef {
            n += 1
            repo.write("a.txt", "\(n)\n")
            let ref = try await Snapshotter().snapshot(worktree: repo.url, host: "mini", include: [])
            let tips = try await store.tips(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey)
            let bundle = try await BundleMaker().bundle(worktree: repo.url, snapshot: ref, haves: tips)
            try await store.receive(controller: controller, bundle: bundle, ref: ref)
            return ref
        }
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func fill(_ lease: CheckoutLease, bytes: Int = 200_000) throws {
        try FileManager.default.createDirectory(at: lease.path.appendingPathComponent("build"), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: lease.path.appendingPathComponent("build/out.o"))
    }

    func bytes(_ url: URL) -> Int {
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        return (e?.allObjects as? [URL] ?? []).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    // MARK: - Lanes

    func testLanePinsTheNamedCheckout() async throws {
        let store = makeStore()
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        let lane3 = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 3)
        XCTAssertEqual(lane3.slot, 3)
        XCTAssertEqual(lane3.path.deletingLastPathComponent().lastPathComponent, "\(ref.wtKey)-3")
        // The same snapshot in another lane is its own checkout, not a share of lane 3.
        let lane1 = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 1)
        XCTAssertEqual(lane1.slot, 1)
        XCTAssertNotEqual(lane1.path, lane3.path)
        // And a run with no lane never joins a lane's checkout, even at the same commit.
        let plain = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertFalse([1, 3].contains(plain.slot), "a laneless run joined lane \(plain.slot)")
        for lease in [lane3, lane1, plain] { await store.release(lease) }
    }

    func testBusyLaneWaitsForItsOwnCheckoutOnly() async throws {
        let store = makeStore()
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        let first = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 2)

        // Other lanes are free, so lane 2's second run must not spill into one of them.
        let done = Done()
        let controller = self.controller
        let second = Task { () -> CheckoutLease in
            let lease = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 2)
            done.set()
            return lease
        }
        let early = await done.wait(seconds: 1)
        XCTAssertFalse(early, "lane 2 was busy; the second run must wait")
        let other = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 0)
        XCTAssertEqual(other.slot, 0, "a free lane is not held up by a busy one")

        await store.release(first)
        let handed = await done.wait(seconds: 20)
        XCTAssertTrue(handed, "releasing the lane hands it to the waiter")
        let lease = try await second.value
        XCTAssertEqual(lease.slot, 2)
        await store.release(lease)
        await store.release(other)
    }

    func testLanePastTheMaximumIsRefused() async throws {
        let store = makeStore(poolSize: 4)
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        do {
            _ = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 4)
            XCTFail("lane 4 of 4 should be refused")
        } catch let error as SyncError {
            XCTAssertEqual(error, .invalidLane(lane: 4, max: 4))
        }
        // A recipe's pool raises the maximum for that worktree.
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false, pool: 6, lane: 5)
        XCTAssertEqual(lease.slot, 5)
        await store.release(lease)
    }

    func testMaximumIsHonoured() async throws {
        let store = makeStore(poolSize: 3)
        let wt = try Worktree(store, controller)
        var leases: [CheckoutLease] = []
        var last: SnapshotRef?
        for _ in 0..<3 {
            let ref = try await wt.snapshot()
            last = ref
            leases.append(try await store.checkout(controller: controller, ref: ref, pin: false))
        }
        XCTAssertEqual(Set(leases.map(\.slot)), [0, 1, 2])

        let done = Done()
        let ref = try await wt.snapshot()
        let controller = self.controller
        let fourth = Task { () -> CheckoutLease in
            let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
            done.set()
            return lease
        }
        let early = await done.wait(seconds: 1)
        XCTAssertFalse(early, "a fourth distinct snapshot must wait: the maximum is 3")
        XCTAssertEqual(store.queueLength(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey), 1)
        await store.release(leases[0])
        let handed = await done.wait(seconds: 20)
        XCTAssertTrue(handed)
        let lease = try await fourth.value
        XCTAssertLessThan(lease.slot, 3)
        for l in leases.dropFirst() + [lease] { await store.release(l) }
        _ = last
    }

    func testDefaultMaximumIsTenAndTheHostEnvironmentOverridesIt() {
        XCTAssertEqual(Workspace.Limits.standard.maxCheckouts, 10)
        XCTAssertEqual(Workspace.Limits.standard.checkoutIdleTTL, 30 * 60)
        XCTAssertEqual(Workspace.Limits.standard.snapshotTTL, 24 * 3600)
        let set = Workspace.Limits.from(environment: [
            "FLIGHTDECK_MAX_CHECKOUTS": "4", "FLIGHTDECK_CHECKOUT_IDLE_MINUTES": "5",
            "FLIGHTDECK_SNAPSHOT_TTL_HOURS": "6"])
        XCTAssertEqual(set.maxCheckouts, 4)
        XCTAssertEqual(set.checkoutIdleTTL, 5 * 60)
        XCTAssertEqual(set.snapshotTTL, 6 * 3600)
        // Nonsense falls back to the default rather than wedging every run.
        let bad = Workspace.Limits.from(environment: ["FLIGHTDECK_MAX_CHECKOUTS": "0", "FLIGHTDECK_CHECKOUT_IDLE_MINUTES": "soon"])
        XCTAssertEqual(bad, .standard)
    }

    // MARK: - An existing directory

    /// The lane's directory may already exist: a checkout kept from an earlier run (reused in
    /// place, build output and all), or a leftover with no live worktree behind it (replaced).
    /// Either way `git worktree add` must never meet it ("already exists", exit 128).
    func testLaneReusesAnExistingCheckout() async throws {
        let store = makeStore()
        let wt = try Worktree(store, controller)
        let first = try await store.checkout(controller: controller, ref: try await wt.snapshot(), pin: false, pool: nil, lane: 1)
        try fill(first)
        await store.release(first)

        let ref = try await wt.snapshot()
        let again = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 1)
        XCTAssertEqual(again.path, first.path)
        XCTAssertTrue(exists(again.path.appendingPathComponent("build/out.o")), "reused in place: build output survives")
        XCTAssertEqual(try String(contentsOf: again.path.appendingPathComponent("a.txt"), encoding: .utf8), "\(wt.n)\n")
        await store.release(again)
    }

    func testLaneReplacesALeftoverDirectory() async throws {
        let store = makeStore()
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        let first = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 2)
        await store.release(first)
        let fm = FileManager.default
        // The store forgets the worktree (a prune, a restored backup) but the directory stays,
        // with a `.git` file pointing at an admin dir that is gone.
        try fm.removeItem(at: Workspace.adminDir(first.path)!)
        try Data("stale\n".utf8).write(to: first.path.appendingPathComponent("junk.txt"))

        let again = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 2)
        XCTAssertEqual(again.path, first.path)
        XCTAssertFalse(exists(again.path.appendingPathComponent("junk.txt")))
        XCTAssertEqual(try String(contentsOf: again.path.appendingPathComponent("a.txt"), encoding: .utf8), "1\n")
        await store.release(again)

        // And a bare directory with no `.git` at all, a crash between `mkdir` and `add`.
        let bare = first.path.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("\(ref.wtKey)-3/\(ref.worktreeName)")
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: bare.appendingPathComponent("leftover"))
        let third = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 3)
        XCTAssertEqual(third.path.standardizedFileURL, bare.standardizedFileURL)
        XCTAssertFalse(exists(third.path.appendingPathComponent("leftover")))
        await store.release(third)
    }

    // MARK: - The idle reaper

    func testIdleCheckoutIsReapedAfterTheIdleTTL() async throws {
        let clock = Clock(Date())
        let store = makeStore(clock: clock)
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        let lane = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 1)
        try fill(lane)
        let slot = lane.path.deletingLastPathComponent()
        await store.release(lane)

        clock.advance(29 * minute)
        await store.reapIdle()
        XCTAssertTrue(exists(slot), "29 minutes idle is inside the 30 minute TTL")

        clock.advance(2 * minute)
        await store.reapIdle()
        XCTAssertFalse(exists(slot), "past the TTL the checkout and its build output go")
        let records = try TempRepo.git(["worktree", "list", "--porcelain"], in: store.storeURL(controller: controller, repoRoot: ref.repoRoot))
        XCTAssertFalse(records.contains(slot.path), "and git forgets the worktree")

        // The next run in that lane rebuilds it.
        let again = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 1)
        XCTAssertEqual(again.slot, 1)
        await store.release(again)
    }

    func testCheckoutInUseIsNeverReaped() async throws {
        let clock = Clock(Date())
        let store = makeStore(clock: clock)
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        let running = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: 0)
        try fill(running)

        // A long run: far past both TTLs, with the lease held throughout.
        clock.advance(48 * hour)
        await store.reapIdle()
        XCTAssertTrue(exists(running.path.appendingPathComponent("build/out.o")), "a held checkout is not idle")
        XCTAssertTrue(exists(store.storeURL(controller: controller, repoRoot: ref.repoRoot)), "nor is its repo stale")
        await store.release(running)

        // Released just now: the clock restarts at the release, not at the lease.
        await store.reapIdle()
        XCTAssertTrue(exists(running.path.appendingPathComponent("build/out.o")))
    }

    func testStaleRepoIsPrunedAfterTheSnapshotTTL() async throws {
        let clock = Clock(Date())
        let store = makeStore(clock: clock)
        let stale = try Worktree(store, controller, tag: "stale")
        let live = try Worktree(store, controller, tag: "live")
        let staleRef = try await stale.snapshot()
        let liveRef = try await live.snapshot()
        let a = try await store.checkout(controller: controller, ref: staleRef, pin: false, pool: nil, lane: 0)
        try fill(a, bytes: 2_000_000)
        await store.release(a)
        let staleRepo = store.storeURL(controller: controller, repoRoot: staleRef.repoRoot).deletingLastPathComponent()
        let liveRepo = store.storeURL(controller: controller, repoRoot: liveRef.repoRoot).deletingLastPathComponent()
        XCTAssertNotEqual(staleRepo, liveRepo)

        clock.advance(23 * hour)
        // The live repo is run again; the stale one never is.
        let b = try await store.checkout(controller: controller, ref: try await live.snapshot(), pin: false, pool: nil, lane: 0)
        await store.release(b)
        await store.reapIdle()
        XCTAssertTrue(exists(staleRepo), "inside the snapshot TTL the repo stays, though its checkout is already reaped")
        XCTAssertFalse(exists(a.path), "the idle checkout went at 30 minutes")

        clock.advance(2 * hour)
        let before = bytes(store.root)
        await store.reapIdle()
        XCTAssertFalse(exists(staleRepo), "no run for 24 hours: the whole snapshot directory goes")
        XCTAssertTrue(exists(liveRepo.appendingPathComponent("store.git")), "a repo that still gets runs stays")
        XCTAssertLessThan(bytes(store.root), before)
    }

    func testDiskReclaimedByASimulatedBurst() async throws {
        let clock = Clock(Date())
        let store = makeStore(clock: clock, poolSize: 10)
        let wt = try Worktree(store, controller)
        let ref = try await wt.snapshot()
        var leases: [CheckoutLease] = []
        for lane in 0..<6 {
            let lease = try await store.checkout(controller: controller, ref: ref, pin: false, pool: nil, lane: lane)
            try fill(lease, bytes: 5_000_000)
            leases.append(lease)
        }
        for lease in leases { await store.release(lease) }
        let full = bytes(store.root)
        clock.advance(31 * minute)
        await store.reapIdle()
        let afterCheckouts = bytes(store.root)
        clock.advance(25 * hour)
        await store.reapIdle()
        let afterRepo = bytes(store.root)
        print("DISK RECLAIMED: burst of 6 lanes \(full) bytes; after idle reap \(afterCheckouts) (-\(full - afterCheckouts)); after snapshot prune \(afterRepo)")
        XCTAssertLessThan(afterCheckouts, full - 6 * 5_000_000 + 1)
        XCTAssertLessThan(afterRepo, afterCheckouts)
    }
}
