import FleetKit
import HostKit
import XCTest
@testable import FlightDeck

/// `[infra.<name>] seed`: when a machine reaches `ready`, its repo store is seeded from the git
/// remote before the first sync (`StoreSeeding.swift`). Driven through `FakeStoreSeeder`; the
/// host's fetch itself is HostKit's `StoreSeedTests`.
@MainActor
final class InfraSeedTests: XCTestCase {
    var h: InfraHarness!
    override func setUp() async throws { h = try InfraHarness() }
    override func tearDown() async throws { h = nil }

    func config(seed: InfraConfig.SeedConfig? = .init(), onOnline: String? = nil) -> InfraConfig {
        InfraConfig(source: .preset("aws-linux"), region: "us-east-1", instanceType: "t3.small", ttl: .init(seconds: 3600),
                    idle: .init(seconds: 1800), onOnline: onOnline, seed: seed)
    }

    func up(_ name: String = "gpu", seed: InfraConfig.SeedConfig? = .init(), onOnline: String? = nil,
            instance: String = "i-1") async throws -> InfraMachine {
        h.tofu.outputs = TofuOutputs(address: "198.51.100.7", instanceID: instance, hourlyUSD: nil)
        h.hostComesOnline(after: .applied)
        return try await h.service.up(name: name, config: config(seed: seed, onOnline: onOnline), repoRoot: h.repo,
                                      owner: InfraServiceTests.infraOwner) { self.h.events.append($0) }
    }

    func settle() async { for _ in 0..<20 { await Task.yield() } }

    func status(_ name: String = "gpu") throws -> String? {
        h.service.wire(try XCTUnwrap(h.registry.machine(named: name)), now: h.now).seed
    }

    // MARK: - off

    /// Without `seed` nothing about a machine changes: no seed, no gate, no SEED status.
    func testWithoutSeedNothingIsSeeded() async throws {
        let m = try await up(seed: nil)
        XCTAssertTrue(h.seeder.calls.isEmpty)
        XCTAssertNil(m.seedConfig); XCTAssertNil(h.registry.machine(named: "gpu")?.seed)
        XCTAssertFalse(h.seedGate.isSeeding("gpu"))
        XCTAssertNil(try status())
        XCTAssertFalse(h.events.contains { if case .progress(let l) = $0 { return l.contains("seed") }; return false })
    }

    // MARK: - on

    func testUpSeedsWithoutWaitingAndHoldsTheGateUntilItEnds() async throws {
        let m = try await up(seed: .init(remote: "upstream", ref: "main"))
        XCTAssertEqual(m.state, .ready, "up returned while the seed is still fetching")
        await settle()
        let call = try XCTUnwrap(h.seeder.calls.first)
        XCTAssertEqual(h.seeder.calls.count, 1)
        XCTAssertEqual(call.config, .init(remote: "upstream", ref: "main"))
        XCTAssertEqual(call.repo.standardizedFileURL.path, h.repo.standardizedFileURL.path)
        XCTAssertEqual(call.host, "gpu"); XCTAssertEqual(call.slot, m.slot)
        XCTAssertTrue(h.seedGate.isSeeding("gpu"))
        XCTAssertEqual(try status(), "running")
        XCTAssertTrue(h.events.contains(.progress("seeding gpu's repo store from upstream/main; its first sync waits for it")), "\(h.events)")

        h.seeder.finish(.seeded(commit: "0163a2d34b0123456789abcdef0123456789abcd", seconds: 20.6))
        await settle()
        XCTAssertFalse(h.seedGate.isSeeding("gpu"))
        let run = try XCTUnwrap(h.registry.machine(named: "gpu")?.seed)
        XCTAssertEqual(run.commit, "0163a2d34b0123456789abcdef0123456789abcd")
        XCTAssertEqual(run.seconds, 20.6); XCTAssertEqual(run.instanceID, "i-1"); XCTAssertNotNil(run.finishedAt)
        XCTAssertEqual(try status(), "seeded 0163a2d34b in 21s")
    }

    /// The gate is up before `on_online` starts: a prewarm's first `run --on` must find it.
    func testTheGateIsUpBeforeOnOnlineStarts() async throws {
        var gateUp: Bool?
        h.spawner.onSpawn = { [h] _ in gateUp = MainActor.assumeIsolated { h!.seedGate.isSeeding("gpu") } }
        _ = try await up(onOnline: "./prewarm.sh")
        XCTAssertEqual(gateUp, true)
    }

    /// Every way it can go wrong is a status and the machine stays ready, gate down.
    func testSkippedAndFailedLeaveTheMachineReady() async throws {
        h.seeder.immediate = .skipped("no deploy key; flightdeck infra seed-key gpu register")
        _ = try await up()
        await settle()
        XCTAssertEqual(h.registry.machine(named: "gpu")?.state, .ready)
        XCTAssertFalse(h.seedGate.isSeeding("gpu"))
        XCTAssertEqual(try status(), "skipped (no deploy key; flightdeck infra seed-key gpu register)")

        h.seeder.immediate = .failed("fetch of master from git@github.com:o/r.git failed: Permission denied (publickey).")
        _ = try await up("cpu")
        await settle()
        XCTAssertEqual(h.registry.machine(named: "cpu")?.state, .ready)
        XCTAssertEqual(try status("cpu"), "failed (fetch of master from git@github.com:o/r.git failed: Permission denied (publickey).)")
    }

    func testARecordWithNoEndThatNothingRunsIsInterrupted() {
        var m = InfraMachine.fixture(name: "gpu")
        m.seed = SeedRun(startedAt: h.now, instanceID: "i-1")
        XCTAssertEqual(h.service.wire(m, now: h.now).seed, "interrupted")
    }

    // MARK: - once per instance

    func testTakingOverARunningMachineDoesNotSeedAgain() async throws {
        h.seeder.immediate = .seeded(commit: String(repeating: "a", count: 40), seconds: 3)
        _ = try await up()
        await settle()
        _ = try await h.service.up(name: "gpu", config: config(), repoRoot: h.repo, owner: InfraServiceTests.infraOwner) { _ in }
        await settle()
        XCTAssertEqual(h.seeder.calls.count, 1)
    }

    func testARelaunchAdoptingAnEnrolledMachineSeedsOncePerInstance() async throws {
        h.seeder.immediate = .seeded(commit: String(repeating: "a", count: 40), seconds: 3)
        func enrolling(_ name: String, instance: String, ran: SeedRun?) throws {
            let slot = try h.hosts.enroll(key: .mint(), name: name, endpoints: ["198.51.100.7:47410"]).slot
            var m = InfraMachine.fixture(name: name, repoRoot: h.repo.path, state: .enrolling, slot: slot)
            m.instanceID = instance
            m.seedConfig = .init()
            m.seed = ran
            try h.registry.upsert(m)
            try h.prepareWorkdir(name)
            h.hostOnline(name)
        }
        try enrolling("fresh", instance: "i-1", ran: nil)
        try enrolling("done", instance: "i-2", ran: SeedRun(startedAt: h.now, instanceID: "i-2"))
        try enrolling("recreated", instance: "i-4", ran: SeedRun(startedAt: h.now, instanceID: "i-3", finishedAt: h.now))
        await h.service.resumeAfterLaunch()
        await settle()
        XCTAssertEqual(Set(h.seeder.calls.map(\.host)), ["fresh", "recreated"], "the same instance is never seeded twice")
    }

    // MARK: - gate

    func testTheGateLetsAWaiterGoWhenTheSeedEnds() async {
        let gate = SeedGate()
        let none = await gate.wait(host: "gpu", timeout: 5)
        XCTAssertFalse(none, "no seed, no wait")
        gate.begin(host: "GPU")
        var released = false
        let waiter = Task { @MainActor in
            let waited = await gate.wait(host: "gpu", timeout: 30)
            released = true
            return waited
        }
        await settle()
        XCTAssertFalse(released)
        gate.end(host: "gpu")
        let waited = await waiter.value
        XCTAssertTrue(waited); XCTAssertTrue(released)
    }

    func testTheGateGivesUpAtItsTimeout() async {
        let gate = SeedGate()
        gate.begin(host: "gpu")
        let started = Date()
        let waited = await gate.wait(host: "gpu", timeout: 0.2)
        XCTAssertTrue(waited)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertTrue(gate.isSeeding("gpu"), "the seed itself carries on")
    }

    // MARK: - remotes and keys

    func testGitHubRemotes() {
        for url in ["git@github.com:QuarryApp/quarry.git", "git@github.com:QuarryApp/quarry", "ssh://git@github.com/QuarryApp/quarry.git",
                    "https://github.com/QuarryApp/quarry.git", "https://token@github.com/QuarryApp/quarry", "https://github.com/QuarryApp/quarry/"] {
            XCTAssertEqual(SeedRemote(url: url)?.slug, "QuarryApp/quarry", url)
            XCTAssertEqual(SeedRemote(url: url)?.sshURL, "git@github.com:QuarryApp/quarry.git", url)
        }
        for url in ["git@gitlab.com:a/b.git", "https://example.com/github.com/a/b", "/local/repo", "git@github.com:a/b/c.git",
                    "git@github.com:a/../b.git", "https://github.com/a"] {
            XCTAssertNil(SeedRemote(url: url), url)
        }
    }

    func testTheKeyStoreMakesOnePrivateKeyPerRepo() throws {
        let root = h.root.appendingPathComponent("seed-keys")
        let keys = SeedKeyStore(root: root)
        let remote = try XCTUnwrap(SeedRemote(url: "git@github.com:o/r.git"))
        XCTAssertNil(keys.key(remote))
        let key = try keys.ensure(remote)
        let fm = FileManager.default
        func mode(_ url: URL) throws -> Int { (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1 }
        XCTAssertEqual(try mode(key.privateKey), 0o600)
        for dir in [root, root.appendingPathComponent("github.com"), root.appendingPathComponent("github.com/o"),
                    root.appendingPathComponent("github.com/o/r")] {
            XCTAssertEqual(try mode(dir), 0o700, dir.path)
        }
        XCTAssertTrue(key.publicKey.hasPrefix("ssh-ed25519 "), key.publicKey)
        XCTAssertTrue(key.publicKey.hasSuffix("flightdeck-seed o/r"), key.publicKey)
        XCTAssertTrue(key.fingerprint.hasPrefix("SHA256:"), key.fingerprint)
        let pem = try String(contentsOf: key.privateKey, encoding: .utf8)
        XCTAssertTrue(pem.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"))
        // No passphrase: ssh-keygen can read it without one.
        XCTAssertEqual(try keys.ensure(remote), key, "ensure keeps an existing key")

        let rotated = try keys.rotate(remote)
        XCTAssertEqual(rotated.old, key)
        XCTAssertNotEqual(rotated.new.publicKey, key.publicKey)
        XCTAssertEqual(try mode(rotated.new.privateKey), 0o600)
        try keys.remove(remote)
        XCTAssertNil(keys.key(remote))
        XCTAssertFalse(fm.fileExists(atPath: key.privateKey.path))
    }

    /// GitHub's published ed25519 host key, checked against its published fingerprint, so a
    /// typo in the pin can never make every seed fail host-key verification.
    func testThePinnedHostKeyIsGitHubs() throws {
        let file = h.root.appendingPathComponent("known_hosts")
        try SeedRemote.knownHosts.write(to: file, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        p.arguments = ["-l", "-E", "sha256", "-f", file.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertTrue(out.contains("SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"), out)
    }

    // MARK: - the live seeder, up to the link

    /// The real seeder on a real repo whose origin is GitHub, with a key: it gets as far as the
    /// link (here none), so it read the remote, parsed it and found the key. cloudq2's first
    /// seeded UP was skipped as "not a github.com remote" for a remote that parses here.
    func testTheLiveSeederReadsAGitHubRemoteAndFindsItsKey() async throws {
        let repo = h.root.appendingPathComponent("seeded-repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git", "-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@t"] + args
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        }
        try git("init", "-q")
        try git("commit", "-q", "--allow-empty", "-m", "root")
        try git("remote", "add", "origin", "git@github.com:QuarryApp/quarry.git")
        let keys = SeedKeyStore(root: h.root.appendingPathComponent("seed-keys"))
        let seeder = LiveStoreSeeder(keys: keys, hosts: h.hosts)

        let noKey = await seeder.seed(repo: repo, config: .init(), host: "gpu", slot: UUID())
        XCTAssertEqual(noKey, .skipped("no deploy key; flightdeck infra seed-key gpu register"))
        _ = try keys.ensure(try XCTUnwrap(SeedRemote(url: "git@github.com:QuarryApp/quarry.git")))
        let noLink = await seeder.seed(repo: repo, config: .init(), host: "gpu", slot: UUID())
        XCTAssertEqual(noLink, .skipped("gpu is not connected"))

        try git("remote", "set-url", "origin", "git@gitlab.com:a/b.git")
        let gitlab = await seeder.seed(repo: repo, config: .init(), host: "gpu", slot: UUID())
        XCTAssertEqual(gitlab, .skipped("origin is \"git@gitlab.com:a/b.git\", not a github.com remote"), "the skip names what git said")
    }

    // MARK: - wire

    func testSeedKeyRequestAndFrameRoundTrip() throws {
        for action in [InfraRequest.SeedKeyAction.show, .create, .rotate, .remove] {
            let r = FleetRequest.infra(.seedKey(name: "gpu", cwd: "/r", action: action))
            XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(r)), r)
        }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(String(decoding: try e.encode(FleetRequest.infra(.seedKey(name: "gpu", cwd: "/r", action: .create))), as: UTF8.self),
                       #"{"action":"create","cwd":"/r","name":"gpu","op":"infra.seedKey"}"#)
        XCTAssertTrue(InfraRequest.seedKey(name: "g", cwd: "/", action: .show).isReadOnly)
        XCTAssertFalse(InfraRequest.seedKey(name: "g", cwd: "/", action: .create).isReadOnly)
        XCTAssertFalse(FleetService.phoneMayRequest(.seedKey(name: "g", cwd: "/", action: .show)))
        let frame = ServerFrame.infraSeedKey(cid: 3, WireSeedKey(repo: "o/r", remote: "origin", ref: "master", publicKey: "ssh-ed25519 AAAA c",
                                                                 fingerprint: "SHA256:x", path: "/k/id_ed25519", title: "flightdeck-seed-gpu",
                                                                 previousPublicKey: "ssh-ed25519 BBBB c"))
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
        XCTAssertEqual(frame.correlationID, 3)
    }

    /// An older Mac's machine (no `seed`) encodes without the field, so an older CLI reads it.
    func testAMachineWithoutSeedOmitsTheField() throws {
        let data = try JSONEncoder().encode(h.service.wire(.fixture(name: "gpu"), now: h.now))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"seed\""))
    }
}
