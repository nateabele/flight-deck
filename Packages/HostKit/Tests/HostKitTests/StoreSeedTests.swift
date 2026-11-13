import XCTest
@testable import HostKit

/// `sync.seed` on the host (`StoreSeed.swift`): a branch of the remote fetched into the store
/// as a tip, so the controller's first bundle carries only what the remote lacks. GitHub is
/// played by a local repo behind a fake ssh, which records what the real one would be handed.
final class StoreSeedTests: XCTestCase {
    let controller = UUID()
    let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nnot-a-real-key\n-----END OPENSSH PRIVATE KEY-----\n"

    /// A repo with real weight: 30 commits each adding 40 KB of incompressible bytes, so "the
    /// delta is small" is measured against a full history that is not.
    func makeRemote(commits: Int = 30) throws -> TempRepo {
        let repo = try TempRepo()
        for i in 0..<commits {
            var bytes = [UInt8](repeating: 0, count: 40_000)
            for j in bytes.indices { bytes[j] = UInt8.random(in: 0...255) }
            try Data(bytes).write(to: repo.url.appendingPathComponent("blob\(i).bin"))
            repo.write("log.txt", "commit \(i)\n")
            try repo.commitAll("c\(i)")
        }
        return repo
    }

    /// A stand-in for ssh: logs the mode of the key it was handed and every argument, then
    /// serves the request from the local repo (`git-upload-pack '<path>'`, the last argument),
    /// or fails as GitHub does for a key it does not know.
    func fakeSSH(_ dir: URL, fail: Bool = false, delay: Double = 0) throws -> @Sendable (URL, URL) -> String {
        let script = dir.appendingPathComponent("fake-ssh")
        let body = """
        #!/bin/sh
        log='\(dir.path)/ssh.log'
        perm=$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1")
        echo "key-mode $perm" >> "$log"
        echo "known-hosts $(cat "$2")" >> "$log"
        shift 2
        echo "args $*" >> "$log"
        touch '\(dir.path)/started'
        \(delay > 0 ? "sleep \(delay)" : "")
        \(fail ? "echo 'git@github.com: Permission denied (publickey).' >&2; exit 255" : "")
        for a; do last=$a; done
        eval "$last"
        """
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return { key, knownHosts in "'\(script.path)' '\(key.path)' '\(knownHosts.path)'" }
    }

    func request(_ remote: TempRepo, branch: String = "seedsrc") throws -> SeedRequest {
        SeedRequest(repoRoot: try remote.git("rev-list", "--max-parents=0", "HEAD"),
                    url: "git@github.com:" + remote.url.path, branch: branch, key: key,
                    knownHosts: "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n")
    }

    func log(_ dir: URL) -> String {
        (try? String(contentsOf: dir.appendingPathComponent("ssh.log"), encoding: .utf8)) ?? ""
    }

    func size(_ url: URL) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
    }

    // MARK: -

    func testSeedFetchesTheBranchAsATipAndDeletesTheKey() async throws {
        let remote = try makeRemote(commits: 3)
        try remote.git("branch", "-f", "seedsrc", "HEAD~1")
        let root = TempRepo.scratch(), tools = TempRepo.scratch()
        let store = Workspace(root: root)
        store.seedSSHHook = try fakeSSH(tools)
        let req = try request(remote)

        let outcome = try await store.seed(controller: controller, request: req)

        let seeded = try remote.git("rev-parse", "seedsrc")
        guard case .seeded(let commit, let seconds) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(commit, seeded)
        XCTAssertGreaterThanOrEqual(seconds, 0)
        // `tips` reports it as it reports any worktree's head, with no change of its own.
        let tips = try await store.tips(controller: controller, repoRoot: req.repoRoot, wtKey: "anywt")
        XCTAssertEqual(tips, [seeded])
        let storeGit = store.storeURL(controller: controller, repoRoot: req.repoRoot)
        XCTAssertEqual(try TempRepo.git(["rev-parse", "refs/fd/heads/seed-seedsrc"], in: storeGit), seeded)
        // The key was on disk at 0600 for the fetch, beside the pinned host key, and is gone now.
        XCTAssertTrue(log(tools).contains("key-mode 600"), log(tools))
        XCTAssertTrue(log(tools).contains("known-hosts github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"), log(tools))
        let keys = root.appendingPathComponent("seed-keys")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: keys.path)) ?? [], [])
    }

    /// The point of it all: after a seed, the controller's first bundle is the commits the
    /// remote lacks, not the history; and hostd's receive and tree check pass on the seeded
    /// store, so the run that follows checks out normally.
    func testFirstSyncAfterASeedSendsOnlyTheDelta() async throws {
        let remote = try makeRemote()
        try remote.git("branch", "-f", "seedsrc", "HEAD~2")
        let local = remote   // the Mac's clone: the same repo, two commits ahead of the seed
        local.write("wip.txt", "uncommitted work\n")

        let ref = try await Snapshotter().snapshot(worktree: local.url, host: "cloud", include: [])
        let full = try await BundleMaker().bundle(worktree: local.url, snapshot: ref, haves: [])

        let store = Workspace(root: TempRepo.scratch())
        store.seedSSHHook = try fakeSSH(TempRepo.scratch())
        _ = try await store.seed(controller: controller, request: try request(remote))
        let tips = try await store.tips(controller: controller, repoRoot: ref.repoRoot, wtKey: ref.wtKey)
        let delta = try await BundleMaker().bundle(worktree: local.url, snapshot: ref, haves: tips)

        let fullBytes = try size(full), deltaBytes = try size(delta)
        XCTAssertGreaterThan(fullBytes, 1_000_000, "the fixture's history is meant to weigh something")
        XCTAssertLessThan(deltaBytes, fullBytes / 8, "full \(fullBytes) B, after seed \(deltaBytes) B")
        print("seed delta: full history \(fullBytes) B, first sync after a seed 2 commits old \(deltaBytes) B")

        try await store.receive(controller: controller, bundle: delta, ref: ref)
        let lease = try await store.checkout(controller: controller, ref: ref, pin: false)
        XCTAssertEqual(try String(contentsOf: lease.path.appendingPathComponent("wip.txt"), encoding: .utf8), "uncommitted work\n")
        await store.release(lease)
    }

    func testAStoreThatAlreadyHoldsTheRepoIsNotSeeded() async throws {
        let remote = try makeRemote(commits: 2)
        try remote.git("branch", "-f", "seedsrc", "HEAD")
        let store = Workspace(root: TempRepo.scratch()), tools = TempRepo.scratch()
        store.seedSSHHook = try fakeSSH(tools)
        let ref = try await Snapshotter().snapshot(worktree: remote.url, host: "cloud", include: [])
        let bundle = try await BundleMaker().bundle(worktree: remote.url, snapshot: ref, haves: [])
        try await store.receive(controller: controller, bundle: bundle, ref: ref)

        let outcome = try await store.seed(controller: controller, request: try request(remote))

        XCTAssertEqual(outcome, .skipped(reason: "the host already holds this repo"))
        XCTAssertEqual(log(tools), "", "nothing was fetched, so no key was ever written")
    }

    /// Every failure is the controller's "no seed": the host leaves no half-made store (the
    /// first sync then creates its own, as it always did) and no key on disk.
    func testAFailedFetchLeavesNoStoreAndNoKey() async throws {
        let remote = try makeRemote(commits: 2)
        try remote.git("branch", "-f", "seedsrc", "HEAD")
        let root = TempRepo.scratch()
        let store = Workspace(root: root)
        store.seedSSHHook = try fakeSSH(TempRepo.scratch(), fail: true)
        let req = try request(remote)

        let error = await thrown { try await store.seed(controller: self.controller, request: req) }

        let failure = try XCTUnwrap(error as? DelegationError)
        XCTAssertEqual(failure.code, "seed_failed")
        XCTAssertTrue(failure.message.contains("Permission denied (publickey)"), failure.message)
        XCTAssertFalse(failure.message.contains("BEGIN OPENSSH"), "the key never reaches a message")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storeURL(controller: controller, repoRoot: req.repoRoot).path))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("seed-keys").path)) ?? [], [])
        let tips = try await store.tips(controller: controller, repoRoot: req.repoRoot, wtKey: "wt")
        XCTAssertEqual(tips, [])
    }

    func testAMissingBranchFailsWithGitsReason() async throws {
        let remote = try makeRemote(commits: 1)
        let store = Workspace(root: TempRepo.scratch())
        store.seedSSHHook = try fakeSSH(TempRepo.scratch())
        let req = try request(remote, branch: "no-such-branch")
        let error = await thrown { try await store.seed(controller: self.controller, request: req) }
        let failure = try XCTUnwrap(error as? DelegationError)
        XCTAssertEqual(failure.code, "seed_failed")
        XCTAssertTrue(failure.message.contains("no-such-branch"), failure.message)
    }

    /// Five runs that reach a fresh host mid-seed must not each send the history: a `tips`
    /// asked while the seed is fetching waits for it and answers with the seeded tip.
    func testTipsAskedMidSeedWaitForIt() async throws {
        let remote = try makeRemote(commits: 2)
        try remote.git("branch", "-f", "seedsrc", "HEAD")
        let store = Workspace(root: TempRepo.scratch()), tools = TempRepo.scratch()
        store.seedSSHHook = try fakeSSH(tools, delay: 1.5)
        let req = try request(remote)

        let slot = controller
        let seeding = Task { try await store.seed(controller: slot, request: req) }
        let started = tools.appendingPathComponent("started")
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: started.path), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let tips = try await store.tips(controller: controller, repoRoot: req.repoRoot, wtKey: "wt")
        _ = try await seeding.value

        XCTAssertEqual(tips, [try remote.git("rev-parse", "HEAD")])
    }

    func testRefusesWhatItShouldNotRun() async throws {
        let store = Workspace(root: TempRepo.scratch())
        let root = String(repeating: "a", count: 40)
        func refused(_ r: SeedRequest) async -> String? {
            (await thrown { try await store.seed(controller: self.controller, request: r) } as? DelegationError)?.code
        }
        let good = SeedRequest(repoRoot: root, url: "git@github.com:o/r.git", branch: "master", key: key, knownHosts: "")
        var r = good; r.url = "https://github.com/o/r.git"
        let https = await refused(r)
        XCTAssertEqual(https, "seed_failed")
        r = good; r.url = "-oProxyCommand=evil:x"
        let option = await refused(r)
        XCTAssertEqual(option, "seed_failed")
        r = good; r.branch = "master:refs/heads/x"
        let refspec = await refused(r)
        XCTAssertEqual(refspec, "seed_failed")
        r = good; r.key = "ssh-ed25519 AAAA public"
        let notPrivate = await refused(r)
        XCTAssertEqual(notPrivate, "seed_failed")
    }

    /// The store a seed fills must be the one syncs read: for a repo with several roots (a
    /// merged-in history, as Quarry has five) that is the oldest, whatever order git lists them in.
    func testRepoRootIsTheStoreTheSnapshotNames() async throws {
        let repo = try TempRepo()
        // Committed at fixed times, so "oldest" is decided by the dates, not by luck.
        func commit(_ r: TempRepo, _ file: String, at seconds: Int) throws {
            r.write(file, file + "\n")
            try r.git("add", "-A")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["GIT_COMMITTER_DATE=@\(seconds) +0000", "GIT_AUTHOR_DATE=@\(seconds) +0000", "GIT_CONFIG_GLOBAL=/dev/null",
                           "git", "-C", r.url.path, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", file]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        try commit(repo, "new.txt", at: 2_000_000_000)
        let other = try TempRepo()
        try commit(other, "old.txt", at: 1_000_000_000)
        try repo.git("fetch", "-q", other.url.path, "HEAD:refs/heads/old")
        try repo.git("merge", "-q", "--allow-unrelated-histories", "-m", "merge", "old")
        let roots = try repo.git("rev-list", "--max-parents=0", "HEAD").split(separator: "\n")
        XCTAssertEqual(roots.count, 2)
        let ref = try await Snapshotter().snapshot(worktree: repo.url, host: "cloud", include: [])
        XCTAssertEqual(try Snapshotter().repoRoot(worktree: repo.url), ref.repoRoot)
        XCTAssertEqual(ref.repoRoot, try other.git("rev-parse", "HEAD"), "the oldest root")
    }

    func testSSHCommandPinsTheKeyAndTheHost() throws {
        let cmd = try Workspace.sshCommand(key: URL(fileURLWithPath: "/s/k/id"), knownHosts: URL(fileURLWithPath: "/s/k/known_hosts"))
        for part in ["-F /dev/null", "-i '/s/k/id'", "IdentitiesOnly=yes", "IdentityAgent=none",
                     "UserKnownHostsFile='/s/k/known_hosts'", "GlobalKnownHostsFile=/dev/null",
                     "StrictHostKeyChecking=yes", "BatchMode=yes", "ConnectTimeout=15", "ServerAliveInterval=15"] {
            XCTAssertTrue(cmd.contains(part), "\(part) missing from \(cmd)")
        }
        XCTAssertThrowsError(try Workspace.sshCommand(key: URL(fileURLWithPath: "/it's/id"), knownHosts: URL(fileURLWithPath: "/k")))
    }

    func testNames() {
        XCTAssertTrue(SeedName.isSSHURL("git@github.com:QuarryApp/quarry.git"))
        XCTAssertTrue(SeedName.isSSHURL("ssh://git@github.com/QuarryApp/quarry.git"))
        XCTAssertFalse(SeedName.isSSHURL("https://github.com/QuarryApp/quarry.git"))
        XCTAssertFalse(SeedName.isSSHURL("/local/path"))
        XCTAssertFalse(SeedName.isSSHURL("git@github.com:o/r.git; rm -rf ~"))
        XCTAssertTrue(SeedName.isBranch("master")); XCTAssertTrue(SeedName.isBranch("release/1.0"))
        for bad in ["", "-x", "a..b", "a:b", "a b", "a/", ".a", "a.lock", "x/.y", "a@{1}", "*"] {
            XCTAssertFalse(SeedName.isBranch(bad), bad)
        }
        XCTAssertEqual(SeedName.storeRef("release/1.0"), "refs/fd/heads/seed-release-1.0")
        XCTAssertTrue(SeedName.isRemote("origin")); XCTAssertFalse(SeedName.isRemote("-o")); XCTAssertFalse(SeedName.isRemote("a/b"))
    }

    // MARK: - Wire and capability

    func testWireRoundTripsAndCarriesTheKeyOnlyInItsField() throws {
        let req = DelegationRequest.syncSeed(SeedRequest(repoRoot: String(repeating: "b", count: 40), url: "git@github.com:o/r.git",
                                                         branch: "master", key: key, knownHosts: "github.com ssh-ed25519 AAAA\n"))
        let data = try JSONEncoder().encode(req)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["op"] as? String, "sync.seed")
        XCTAssertEqual(Set(object.keys), ["op", "repoRoot", "url", "branch", "key", "knownHosts"])
        XCTAssertEqual(try JSONDecoder().decode(DelegationRequest.self, from: data), req)
        XCTAssertEqual(req.capability, .seed)
        XCTAssertFalse(SeedRequest(repoRoot: "r", url: "u", branch: "b", key: key, knownHosts: "").redacted.contains("BEGIN"))

        for reply in [DelegationReply.syncSeed(.seeded(commit: String(repeating: "c", count: 40), seconds: 12.5)),
                      .syncSeed(.skipped(reason: "the host already holds this repo"))] {
            XCTAssertEqual(try JSONDecoder().decode(DelegationReply.self, from: JSONEncoder().encode(reply)), reply)
        }
    }

    func testTheStandardHostAdvertisesSeeding() {
        let host = DelegationHost.standard(root: TempRepo.scratch(), screenSupported: false)
        XCTAssertTrue(host.capabilities.contains(.seed))
    }
}
