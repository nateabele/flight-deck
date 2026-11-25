import XCTest
@testable import HostKit

/// Companion repos (`--include-repo`): a second repository's snapshot, synced exactly as the
/// main tree is and placed beside or inside the main checkout on the host. Real git in temp
/// dirs, like `SubmoduleSyncTests`.
final class CompanionRepoTests: XCTestCase {
    let controller = UUID()

    // MARK: - Fixtures

    /// Snapshots `repo` and syncs it to `store` the way the controller does.
    @discardableResult
    func push(_ repo: TempRepo, to store: Workspace) async throws -> SnapshotRef {
        let ref = try await Snapshotter().snapshot(worktree: repo.url, host: "mini", include: [])
        let tips = try await store.tips(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey)
        let bundle = try await BundleMaker().bundle(worktree: repo.url, snapshot: ref, haves: tips)
        defer { try? FileManager.default.removeItem(at: bundle) }
        try await store.receive(controller: controller, bundle: bundle, ref: ref)
        return ref
    }

    /// `repo` in a scratch directory of its own, with a `.gitignore` for `build/` and one file.
    func makeRepo(_ name: String, in scratch: URL = TempRepo.scratch(), file: String = "v1\n") throws -> TempRepo {
        let repo = try TempRepo(at: scratch.appendingPathComponent(name))
        repo.write(".gitignore", "build/\n")
        repo.write("lib.txt", file)
        // Its own root commit: identical fixtures made in the same second would otherwise share
        // one (a clone of the same repo), and so one host store. `testCompanionThatIsAnotherCloneOfTheSameRepo`
        // covers that case on purpose.
        repo.write("name.txt", name + "\n")
        try repo.commitAll()
        return repo
    }

    /// The main repo and one companion, synced; the main ref carries the companion's pin.
    func makePair(_ store: Workspace, dest: String = "../jsengine", companionName: String = "jsengine")
        async throws -> (main: TempRepo, companion: TempRepo, ref: SnapshotRef, pin: CompanionPin) {
        let main = try makeRepo("repo")
        let companion = try makeRepo(companionName)
        let pin = CompanionPin(dest: dest, ref: try await push(companion, to: store))
        let ref = try await push(main, to: store).with(companions: [pin])
        return (main, companion, ref, pin)
    }

    func text(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func sibling(_ lease: CheckoutLease, _ name: String) -> URL {
        lease.path.deletingLastPathComponent().appendingPathComponent(name)
    }

    // MARK: - The wire

    func testSnapshotRefOmitsEmptyCompanionsAndRoundTripsPins() throws {
        let plain = SnapshotRef(repoRoot: "r00t", wtKey: "k1", worktreeName: "app", commit: "c0ffee", tree: "7ree")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(String(decoding: try encoder.encode(plain), as: UTF8.self),
                       #"{"commit":"c0ffee","repoRoot":"r00t","tree":"7ree","worktreeName":"app","wtKey":"k1"}"#,
                       "a companion-free snapshot is byte-identical to what earlier builds sent")

        let inner = SnapshotRef(repoRoot: "r11t", wtKey: "k2", worktreeName: "jsengine", commit: "beef", tree: "7ee2")
        let pinned = plain.with(companions: [CompanionPin(dest: "../jsengine", ref: inner)])
        let json = String(decoding: try encoder.encode(pinned), as: UTF8.self)
        XCTAssertTrue(json.contains(#""companions":[{"dest":"../jsengine","ref":{"#), json)
        XCTAssertEqual(try JSONDecoder().decode(SnapshotRef.self, from: Data(json.utf8)), pinned)
        XCTAssertEqual(try JSONDecoder().decode(SnapshotRef.self, from: try encoder.encode(plain)).companions, [])
    }

    /// A host without `include-repo` would decode the pins as an unknown key and run without the
    /// repo; the controller refuses first, as it does for submodules.
    func testUnsupportedHostIsRefusedOnlyWhenThereAreCompanions() {
        let inner = SnapshotRef(repoRoot: "r11t", wtKey: "k2", worktreeName: "jsengine", commit: "beef", tree: "7ee2")
        let plain = SnapshotRef(repoRoot: "r00t", wtKey: "k1", worktreeName: "app", commit: "c0ffee", tree: "7ree")
        let pinned = plain.with(companions: [CompanionPin(dest: "../jsengine", ref: inner)])
        let old: Set<HostCapability> = [.run, .sync, .service, .submodules, .runArgv]

        XCTAssertEqual(pinned.unsupported(on: "mini", capabilities: old)?.code, "include_repo_unsupported")
        XCTAssertTrue(pinned.unsupported(on: "mini", capabilities: old)?.message.contains("update Flight Deck on mini") == true)
        XCTAssertNil(pinned.unsupported(on: "mini", capabilities: old.union([.includeRepo])))
        XCTAssertNil(pinned.unsupported(on: "mini", capabilities: nil), "no helloAck to read: the host decides")
        XCTAssertNil(plain.unsupported(on: "mini", capabilities: old))
    }

    // MARK: - Destinations

    func testDestRules() throws {
        func place(_ dest: String, name: String = "app") throws -> CompanionPlacement {
            try CompanionDest.place(dest, worktreeName: name)
        }
        XCTAssertEqual(try place("../jsengine"), .sibling(["jsengine"]))
        XCTAssertEqual(try place("../deps/jsengine"), .sibling(["deps", "jsengine"]))
        XCTAssertEqual(try place("vendor/x"), .inTree(["vendor", "x"]))
        XCTAssertEqual(try place("vendor/x/"), .inTree(["vendor", "x"]), "one trailing slash is tolerated")
        XCTAssertEqual(try place("../app/vendor"), .inTree(["vendor"]), "a way back into the worktree is in-tree")

        let refused = ["", ".", "..", "/abs/path", "a//b", "a/./b", "./a", "a/../b", "../../x", "x/..", "../app", "../app/",
                       ".git", ".git/hooks", "../app/.git", "../.fd-last-used", "../.fd-companions", "../APP",
                       "a\nb", "a\u{0}b", "../"]
        for dest in refused {
            XCTAssertThrowsError(try place(dest), "\(dest.debugDescription) must be refused") { error in
                XCTAssertEqual((error as? SyncError)?.code, "invalid_include_repo", "\(dest.debugDescription)")
            }
        }
    }

    func testCompanionsMayNotNest() throws {
        func check(_ dests: [String]) throws { try CompanionDest.validateSet(dests, worktreeName: "app") }
        XCTAssertNoThrow(try check(["../a", "../b", "vendor/x"]))
        for clash in [["../a", "../a"], ["../a", "../a/b"], ["vendor", "vendor/x"], ["../app/vendor", "vendor/x"], ["../A", "../a"]] {
            XCTAssertThrowsError(try check(clash), "\(clash)") { error in
                XCTAssertEqual((error as? SyncError)?.code, "invalid_include_repo", "\(clash)")
            }
        }
    }

    // MARK: - Placement

    /// The point of the feature: the sibling repo is in the slot directory, next to the
    /// main worktree, at the dest the controller named, and verified against its tree.
    func testSiblingCompanionIsPlacedBesideTheMainWorktree() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (_, _, ref, _) = try await makePair(store)
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)

        XCTAssertEqual(text(lease.path.appendingPathComponent("lib.txt")), "v1\n")
        XCTAssertEqual(text(sibling(lease, "jsengine/lib.txt")), "v1\n")
        XCTAssertEqual(try TempRepo.git(["rev-parse", "HEAD"], in: sibling(lease, "jsengine")), ref.companions[0].ref.commit)
        // A real worktree of the companion's own store, not a copy and not the main repo's.
        let list = try TempRepo.git(["worktree", "list", "--porcelain"],
                                    in: store.storeURL(controller: controller, repoRoot: ref.companions[0].ref.repoRoot))
        XCTAssertTrue(list.contains(sibling(lease, "jsengine").resolvingSymlinksInPath().path), list)
    }

    func testInTreeCompanionIsExcludedFromTheMainTreeAndItsResult() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (_, _, ref, _) = try await makePair(store, dest: "vendor/js")
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(text(lease.path.appendingPathComponent("vendor/js/lib.txt")), "v1\n")

        // Without the exclude the result's `add -A` records the nested repo as a gitlink, and
        // every run would report a change it did not make.
        let result = try await store.resultCommit(lease: lease, runID: "r1")
        XCTAssertNil(result, "the companion inside the tree must not count as a change to the main tree")
        XCTAssertEqual(try TempRepo.git(Workspace.controllerIgnores(lease.path) + ["status", "--porcelain"], in: lease.path), "",
                       "and the end-of-run status")

        // And it survives a second apply (the main `clean` never sees it).
        await store.release(lease)
        let again = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(text(again.path.appendingPathComponent("vendor/js/lib.txt")), "v1\n")
    }

    /// Builds stay incremental: the companion's ignored output survives the next apply, and its
    /// tracked files move to the new commit.
    func testCompanionIgnoredOutputSurvivesAReapplyAndTrackedFilesMove() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, companion, ref, _) = try await makePair(store)
        let first = try await store.checkout(controller: controller, ref: ref, pin: false)
        let out = sibling(first, "jsengine/build/out.o")
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("obj".utf8).write(to: out)
        try Data("junk".utf8).write(to: sibling(first, "jsengine/junk.txt"))
        await store.release(first)

        companion.write("lib.txt", "v2\n")
        let pin2 = CompanionPin(dest: "../jsengine", ref: try await push(companion, to: store))
        main.write("main.txt", "m\n")
        let ref2 = try await push(main, to: store).with(companions: [pin2])
        let second = try await store.checkout(controller: controller, ref: ref2, pin: false)

        XCTAssertEqual(second.path, first.path, "the same slot")
        XCTAssertEqual(text(sibling(second, "jsengine/lib.txt")), "v2\n")
        XCTAssertEqual(text(sibling(second, "jsengine/build/out.o")), "obj", "ignored build output survives (never -x)")
        XCTAssertFalse(exists(sibling(second, "jsengine/junk.txt")), "untracked, non-ignored files are cleaned")
    }

    /// An uncommitted edit in the companion ships with it, as in the main tree.
    func testCompanionUncommittedAndUntrackedFilesTravel() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let main = try makeRepo("repo")
        let companion = try makeRepo("jsengine")
        companion.write("lib.txt", "edited, not committed\n")
        companion.write("new.txt", "new\n")
        let pin = CompanionPin(dest: "../jsengine", ref: try await push(companion, to: store))
        let ref = try await push(main, to: store).with(companions: [pin])
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(text(sibling(lease, "jsengine/lib.txt")), "edited, not committed\n")
        XCTAssertEqual(text(sibling(lease, "jsengine/new.txt")), "new\n")
    }

    func testCompanionTreeMismatchNamesTheCompanion() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, _, ref, pin) = try await makePair(store)
        let liar = SnapshotRef(repoRoot: pin.ref.repoRoot, wtKey: pin.ref.wtKey, worktreeName: pin.ref.worktreeName,
                               commit: pin.ref.commit, tree: String(repeating: "0", count: 40))
        let bad = try await push(main, to: store).with(companions: [CompanionPin(dest: pin.dest, ref: liar)])

        let error = await thrown { try await store.checkout(controller: controller, ref: bad, pin: false) }
        XCTAssertEqual((error as? SyncError)?.code, "tree_mismatch")
        XCTAssertTrue("\(String(describing: error))".contains("../jsengine"), "names the companion: \(String(describing: error))")
        // The failed checkout gave its slot back (pool of one).
        _ = try await store.checkout(controller: controller, ref: ref, pin: false)
        _ = main
    }

    func testBrokenCompanionWorktreeIsRebuilt() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (_, _, ref, _) = try await makePair(store)
        let first = try await store.checkout(controller: controller, ref: ref, pin: false)
        await store.release(first)
        try FileManager.default.removeItem(at: sibling(first, "jsengine/.git"))

        let second = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(text(sibling(second, "jsengine/lib.txt")), "v1\n")
        XCTAssertNoThrow(try TempRepo.git(["status", "--porcelain"], in: sibling(second, "jsengine")))
    }

    /// A slot reused by a run that names no companion must not leave the last one's repo
    /// lying beside the tree: a build that reads `../jsengine` would find stale code.
    func testStaleCompanionIsRemovedWhenTheNextApplyHasNone() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, _, ref, _) = try await makePair(store)
        let first = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertTrue(exists(sibling(first, "jsengine")))
        await store.release(first)

        let plain = try await push(main, to: store)
        let second = try await store.checkout(controller: controller, ref: plain, pin: false)
        XCTAssertEqual(second.path, first.path)
        XCTAssertFalse(exists(sibling(second, "jsengine")))
    }

    /// A build in the companion can leave read-only directories (a content-addressed cache made
    /// 0555), which a plain delete half-removes, `.git` often with it: the slot's next run then
    /// fails in `worktree add`. The sweep deletes as the checkout's own cleanup does.
    func testStaleCompanionWithReadOnlyBuildOutputIsFullyRemoved() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, _, ref, _) = try await makePair(store)
        let first = try await store.checkout(controller: controller, ref: ref, pin: false)
        let cache = sibling(first, "jsengine/build/cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("o".utf8).write(to: cache.appendingPathComponent("obj"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: cache.path)
        await store.release(first)

        let second = try await store.checkout(controller: controller, ref: try await push(main, to: store), pin: false)
        XCTAssertFalse(exists(sibling(second, "jsengine")), "removed entirely, not left half deleted")
    }

    func testStaleInTreeCompanionIsRemovedToo() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, _, ref, _) = try await makePair(store, dest: "vendor/js")
        let first = try await store.checkout(controller: controller, ref: ref, pin: false)
        await store.release(first)

        let second = try await store.checkout(controller: controller, ref: try await push(main, to: store), pin: false)
        XCTAssertFalse(exists(second.path.appendingPathComponent("vendor/js")))
        let result = try await store.resultCommit(lease: second, runID: "r2")
        XCTAssertNil(result, "and nothing of it reaches the result")
    }

    func testHostRefusesABadDestEvenFromACurrentController() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, companion, _, _) = try await makePair(store)
        let inner = try await push(companion, to: store)
        let base = try await push(main, to: store)
        for dest in ["../../etc", "/etc/cron.d", "../repo", ".git/hooks", "a/../../b"] {
            let ref = base.with(companions: [CompanionPin(dest: dest, ref: inner)])
            let error = await thrown { try await store.checkout(controller: controller, ref: ref, pin: false) }
            XCTAssertEqual((error as? SyncError)?.code, "invalid_include_repo", dest)
        }
        // Nested companions are refused as one set.
        let nested = base.with(companions: [CompanionPin(dest: "../a", ref: inner), CompanionPin(dest: "../a/b", ref: inner)])
        let error = await thrown { try await store.checkout(controller: controller, ref: nested, pin: false) }
        XCTAssertEqual((error as? SyncError)?.code, "invalid_include_repo")
    }

    func testCompanionNeverPushedIsRefusedNotCreated() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, companion, _, _) = try await makePair(store)
        let ghost = SnapshotRef(repoRoot: String(repeating: "a", count: 40), wtKey: "k", worktreeName: "ghost",
                                commit: String(repeating: "b", count: 40), tree: String(repeating: "c", count: 40))
        let ref = try await push(main, to: store).with(companions: [CompanionPin(dest: "../ghost", ref: ghost)])
        let error = await thrown { try await store.checkout(controller: controller, ref: ref, pin: false) }
        XCTAssertEqual((error as? SyncError)?.code, "invalid_include_repo")
        XCTAssertFalse(exists(store.storeURL(controller: controller, repoRoot: ghost.repoRoot)), "no store made up for it")
        _ = companion
    }

    /// A companion is not a companion's host: its own companions are not placed.
    func testNestedCompanionPinsAreRefused() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (main, _, _, pin) = try await makePair(store)
        let deep = pin.ref.with(companions: [pin])
        let ref = try await push(main, to: store).with(companions: [CompanionPin(dest: "../x", ref: deep)])
        let error = await thrown { try await store.checkout(controller: controller, ref: ref, pin: false) }
        XCTAssertEqual((error as? SyncError)?.code, "invalid_include_repo")
    }

    // MARK: - Pool sharing

    func testSlotIsSharedOnlyWhenEveryCompanionMatches() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 2)
        let (main, companion, ref, pin) = try await makePair(store)
        let a = try await store.checkout(controller: controller, ref: ref, pin: false)

        let same = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(same.slot, a.slot, "the same main commit and companions share the slot")

        companion.write("lib.txt", "v2\n")
        let moved = CompanionPin(dest: pin.dest, ref: try await push(companion, to: store))
        let other = try await store.checkout(controller: controller, ref: ref.with(companions: [moved]), pin: false)
        XCTAssertNotEqual(other.slot, a.slot, "a different companion commit must not join a slot holding the old one")
        XCTAssertEqual(text(sibling(a, "jsengine/lib.txt")), "v1\n", "the first run's companion is untouched")
        XCTAssertEqual(text(sibling(other, "jsengine/lib.txt")), "v2\n")
        await store.release(other)   // a pool of two: the third request needs this slot

        let bare = try await store.checkout(controller: controller, ref: ref.with(companions: []), pin: false)
        XCTAssertNotEqual(bare.slot, a.slot, "no companion is not the same as the slot's companion")
        XCTAssertFalse(exists(sibling(bare, "jsengine")), "and the slot it took holds none")
        _ = main
    }

    // MARK: - Rediscovery, disk report, retention

    /// A sibling companion shares the slot directory with the main worktree. Whoever lists the
    /// directory must tell them apart by whose store the `.git` file points into.
    func testWorktreeNamesIgnoresSiblingCompanions() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let main = try makeRepo("repo")
        var pins: [CompanionPin] = []
        for name in ["a1", "a2", "a3", "zz"] {
            pins.append(CompanionPin(dest: "../\(name)", ref: try await push(try makeRepo(name), to: store)))
        }
        let ref = try await push(main, to: store).with(companions: pins)
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)

        let storeURL = store.storeURL(controller: controller, repoRoot: ref.repoRoot)
        XCTAssertEqual(Workspace.worktreeNames(in: lease.path.deletingLastPathComponent(), store: storeURL), ["repo"])
    }

    /// A companion that is another clone of the main repo has the main's root commit, so its
    /// worktree is in the very same store: the store alone cannot say which directory is the
    /// main worktree.
    func testCompanionThatIsAnotherCloneOfTheSameRepoDoesNotPassForTheMainWorktree() async throws {
        let root = TempRepo.scratch()
        let store = Workspace(root: root, poolSize: 1)
        let main = try makeRepo("repo")
        let scratch = TempRepo.scratch()
        try TempRepo.git(["clone", "-q", main.url.path, scratch.appendingPathComponent("a-clone").path], in: scratch)
        let clone = try TempRepo(at: scratch.appendingPathComponent("a-clone"))
        let pin = CompanionPin(dest: "../a-clone", ref: try await push(clone, to: store))
        let ref = try await push(main, to: store).with(companions: [pin])
        XCTAssertEqual(pin.ref.repoRoot, ref.repoRoot, "the premise: one store for both")
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        await store.release(lease)
        XCTAssertEqual(text(sibling(lease, "a-clone/name.txt")), "repo\n")

        let fresh = Workspace(root: root, poolSize: 1)
        let found = try await fresh.existingCheckout(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey)
        XCTAssertEqual(found.path.lastPathComponent, "repo")
    }

    func testExistingCheckoutAfterRestartFindsTheMainWorktreeNotACompanion() async throws {
        let root = TempRepo.scratch()
        let store = Workspace(root: root, poolSize: 1)
        let main = try makeRepo("repo")
        var pins: [CompanionPin] = []
        for name in ["a1", "a2", "a3", "zz"] {
            pins.append(CompanionPin(dest: "../\(name)", ref: try await push(try makeRepo(name), to: store)))
        }
        let ref = try await push(main, to: store).with(companions: pins)
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        await store.release(lease)

        // A new hostd: nothing in memory, the checkout is found on disk.
        let fresh = Workspace(root: root, poolSize: 1)
        let found = try await fresh.existingCheckout(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey)
        XCTAssertEqual(found.path.lastPathComponent, "repo")
        XCTAssertEqual(found.ref.commit, ref.commit)
    }

    func testUsageCountsCompanionBytesUnderTheMainWorktreeAndListsNoCompanionRow() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let (_, _, ref, _) = try await makePair(store)
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        try Data(count: 200_000).write(to: sibling(lease, "jsengine/build-big.bin"))
        await store.release(lease)

        let rows = try await store.usage(controller: controller)
        let mine = rows.filter { $0.repoRoot == ref.repoRoot }
        XCTAssertEqual(mine.map(\.worktreeName).sorted(), ["", "repo"], "a companion's slot copy is not a worktree row: \(rows)")
        XCTAssertGreaterThan(mine.first { $0.worktreeName == "repo" }?.bytes ?? 0, 200_000, "its bytes count under the main worktree")
        // The companion's own repo is an ordinary store row.
        XCTAssertTrue(rows.contains { $0.repoRoot == ref.companions[0].ref.repoRoot && $0.worktreeName == "" }, "\(rows)")
    }

    func testGCEvictsTheSlotWithItsCompanionAndTheNextRunRebuildsBoth() async throws {
        let t0 = Date()
        // snapshotTTL pinned past the gc, as the retention tests pin it: this checks that the
        // store outlives an evicted slot, not the idle-repo reaper that would delete it whole.
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1, checkoutIdleTTL: 3 * 24 * 3600,
                              snapshotTTL: 30 * 24 * 3600, clock: { t0 },
                              freeSpace: { _ in VolumeSpace(available: 1 << 50, total: 1 << 50) })
        let (_, _, ref, _) = try await makePair(store)
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        let slot = lease.path.deletingLastPathComponent()
        await store.release(lease)

        try await store.gc(now: t0.addingTimeInterval(4 * 24 * 3600))
        XCTAssertFalse(exists(slot), "the slot goes with its companion beside the main worktree")

        // The companion store still lists the deleted worktree; placing again prunes it first.
        let again = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(text(sibling(again, "jsengine/lib.txt")), "v1\n")
        XCTAssertEqual(text(again.path.appendingPathComponent("lib.txt")), "v1\n")
    }

    // MARK: - Results

    func testCompanionChangesNamesOnlyCompanionsWithTrackedChanges() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let main = try makeRepo("repo")
        let quiet = CompanionPin(dest: "../quiet", ref: try await push(try makeRepo("quiet"), to: store))
        let busy = CompanionPin(dest: "../busy", ref: try await push(try makeRepo("busy"), to: store))
        let ref = try await push(main, to: store).with(companions: [quiet, busy])
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)

        // Build output and scratch files are not changes; a tracked file is.
        try FileManager.default.createDirectory(at: sibling(lease, "quiet/build"), withIntermediateDirectories: true)
        try Data("o".utf8).write(to: sibling(lease, "quiet/build/out.o"))
        try Data("scratch".utf8).write(to: sibling(lease, "quiet/scratch.txt"))
        try Data("changed\n".utf8).write(to: sibling(lease, "busy/lib.txt"))

        let changed = await store.companionChanges(lease: lease)
        XCTAssertEqual(changed, ["../busy"])
    }

    /// The run's output ends with one `flightdeck: warning:` line per changed companion, which
    /// is all the controller learns of it.
    func testRunLifecycleWarnsOncePerChangedCompanion() async throws {
        let store = Workspace(root: TempRepo.scratch(), poolSize: 1)
        let main = try makeRepo("repo")
        let quiet = CompanionPin(dest: "../quiet", ref: try await push(try makeRepo("quiet"), to: store))
        let busy = CompanionPin(dest: "../busy", ref: try await push(try makeRepo("busy"), to: store))
        let ref = try await push(main, to: store).with(companions: [quiet, busy])
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        try Data("changed\n".utf8).write(to: sibling(lease, "busy/lib.txt"))

        func spec(service: Bool) -> RunSpec {
            RunSpec(command: "x", subdir: "", env: [:], pty: false, screen: false, service: service, downCommand: nil, ports: [])
        }
        let notices = await RunLifecycle.workspace(store).notices(lease, "r1", spec(service: false))
        XCTAssertEqual(notices.count, 1, "\(notices)")
        XCTAssertTrue(notices[0].hasPrefix("warning: "), notices[0])
        XCTAssertTrue(notices[0].contains("../busy"), notices[0])
        let service = await RunLifecycle.workspace(store).notices(lease, "r1", spec(service: true))
        XCTAssertEqual(service, [], "a service's tree is the user's long-lived checkout, not a command's output")
    }
}
