import FleetKit
import HostKit
import XCTest
@testable import FlightDeck

// MARK: - Fakes

/// An in-memory channel: what the service writes is captured, what the test queues is read.
final class FakeByteChannel: ByteChannel, @unchecked Sendable {
    let id: ChannelID
    var written = Data()
    var toRead: [Data]
    var finished = false
    var cancelled = false
    init(id: ChannelID, toRead: [Data] = []) { self.id = id; self.toRead = toRead }
    func write(_ data: Data) async throws { written.append(data) }
    func read() async throws -> Data? { toRead.isEmpty ? nil : toRead.removeFirst() }
    func finish() async { finished = true }
    func cancel() { cancelled = true }
}

/// A host, keeping exactly the `HostLinking.events` contract `LiveHostLink` must (Ruling 18:
/// one host attach per run, fanned out to every local subscriber): events buffered from the
/// start, any number of concurrent subscribers each from its own offset, a chunk straddling
/// the offset cut to start there, and replay in the order state, output, end.
@MainActor
final class FakeHostLink: HostLinking {
    let name: String
    var isConnected = true
    var requests: [DelegationRequest] = []
    var nextRun = 0
    /// Bytes the next pulled channel (`run.result`/`run.artifacts`) will carry.
    var resultBytes: Data?
    var resultCommit: String?
    var nextChannel: ChannelID = 1
    /// Thrown by the next `run.start`, as a host `err` reaches the controller.
    var failStart: Error?
    /// Thrown by every `service.down`.
    var downError: Error?
    var channels: [FakeByteChannel] = []
    private var events: [String: [RunEvent]] = [:]
    private var continuations: [String: [UUID: (Int64, AsyncThrowingStream<RunEvent, Error>.Continuation)]] = [:]
    /// How many subscriptions are open per run, for the fan-out test.
    func subscribers(_ runID: String) -> Int { continuations[runID]?.count ?? 0 }

    init(name: String) { self.name = name }

    func request(_ request: DelegationRequest) async throws -> DelegationReply {
        requests.append(request)
        switch request {
        case .syncTips: return .syncTips(tips: [])
        case .syncPush: return .syncPush
        case .runStart:
            if let failStart { throw failStart }
            nextRun += 1
            return .runStart(runID: "h\(nextRun)")
        case .runCancel: return .runCancel
        case .runResult: return .runResult(commit: resultCommit)
        case .runArtifacts: return .runArtifacts(found: false)
        case .runAck: return .runAck
        case .serviceDown(let id):
            if let downError { throw downError }
            emit(id, .exited(.signal(15)))
            return .serviceDown
        case .serviceSync: return .serviceSync
        case .portOpen: return .portOpen
        default: throw HostLinkError.remote(code: "unsupported", message: "fake")
        }
    }

    func openChannel() async throws -> any ByteChannel {
        let channel = FakeByteChannel(id: nextChannel, toRead: resultBytes.map { [$0] } ?? [])
        nextChannel += 2
        channels.append(channel)
        return channel
    }

    nonisolated func events(runID: String, localID: String, from offset: Int64) -> AsyncThrowingStream<RunEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in
                let history = self.events[runID, default: []]
                // State first, then output, then the end (A2's replay order).
                let state = history.filter { if case .queued = $0 { return true }; if case .started = $0 { return true }; return false }
                for event in state.suffix(1) + history.filter({ if case .output = $0 { return true }; return false }) {
                    Self.deliver(event, from: offset, to: continuation)
                }
                if let end = history.first(where: Self.isEnd) {
                    continuation.yield(end)
                    return continuation.finish()
                }
                let key = UUID()
                self.continuations[runID, default: [:]][key] = (offset, continuation)
                // A cancelled subscriber's stream ends and frees its slot (the contract's
                // "Cancellation"), which is what lets a test count what is still subscribed.
                continuation.onTermination = { _ in
                    Task { @MainActor in self.continuations[runID]?[key] = nil }
                }
            }
        }
    }

    func emit(_ runID: String, _ event: RunEvent) {
        events[runID, default: []].append(event)
        for (offset, continuation) in continuations[runID, default: [:]].values {
            Self.deliver(event, from: offset, to: continuation)
            if Self.isEnd(event) { continuation.finish() }
        }
        if Self.isEnd(event) { continuations[runID] = nil }
    }

    /// Ends every open stream for `runID` with `error`, as `LiveHostLink` does when the host
    /// answers a `run.attach` with `unknown_run`.
    func fail(_ runID: String, _ error: Error) {
        for (_, continuation) in continuations[runID, default: [:]].values { continuation.finish(throwing: error) }
        continuations[runID] = nil
    }

    private static func isEnd(_ event: RunEvent) -> Bool {
        switch event {
        case .exited, .serviceDied: return true
        default: return false
        }
    }

    private static func deliver(_ event: RunEvent, from offset: Int64,
                                to continuation: AsyncThrowingStream<RunEvent, Error>.Continuation) {
        guard case .output(let stream, let at, let data) = event else {
            continuation.yield(event)
            return
        }
        let end = at + Int64(data.count)
        guard end > offset else { return }
        let skip = Int(max(0, offset - at))
        continuation.yield(.output(stream: stream, offset: at + Int64(skip), data: Data(data.dropFirst(skip))))
    }
}

@MainActor
final class FakeHosts: DelegationHostDirectory {
    var links: [String: FakeHostLink] = [:]
    var hostNames: [String] { links.keys.sorted() }
    func link(named name: String) throws -> any HostLinking {
        guard let link = links[name] else {
            throw DelegationError(code: "host_offline", message: "\(name) is offline (last seen 4m ago)")
        }
        return link
    }
    /// What retention let go, in order.
    var forgotten: [DelegatedRun] = []
    func forget(_ runs: [DelegatedRun]) { forgotten += runs }
}

final class FakeReservation: PortReservation, @unchecked Sendable {
    let forwards: [PortForward]
    var released = 0
    /// What `startForwarding` was handed: one opener per remote port.
    var opener: ((UInt16) -> any ChannelOpening)?
    init(forwards: [PortForward] = []) { self.forwards = forwards }
    func startForwarding(_ connect: @escaping @Sendable (UInt16) -> any ChannelOpening) { opener = connect }
    func release() { released += 1 }
}

final class FakePreflight: Preflighting {
    var failure: DelegationError?
    var plans: [DelegationPlan] = []
    var reservations: [FakeReservation] = []
    var forwards: [PortForward] = []
    func preflight(_ plan: DelegationPlan, link: any HostLinking) async throws -> any PortReservation {
        plans.append(plan)
        if let failure { throw failure }
        let reservation = FakeReservation(forwards: forwards)
        reservations.append(reservation)
        return reservation
    }
}

final class FakeSync: SnapshotMaking, BundleMaking, @unchecked Sendable {
    var snapshots = 0
    /// Every bundle file made, for the test's tearDown to remove.
    var made: [URL] = []
    /// The worktrees snapshotted and bundled, in order: a companion is one more of each.
    var snapshotted: [URL] = []
    var bundled: [URL] = []
    /// Gives every repo but "proj" a store and key of its own (for a companion's tips).
    var distinctRepos = false
    /// A snapshot error per worktree path, as the real snapshotter refuses LFS or a dirty submodule.
    var failures: [String: Error] = [:]
    func snapshot(worktree: URL, host: String, include: [String]) async throws -> SnapshotRef {
        snapshots += 1
        snapshotted.append(worktree)
        if let failure = failures[worktree.path] { throw failure }
        // Every repo its own store and key (the main tree's are "root" and "wt", as ever), so a
        // test can tell the companion's `sync.tips` from the main tree's.
        let main = !distinctRepos || worktree.lastPathComponent == "proj"
        return SnapshotRef(repoRoot: main ? "root" : "root-\(worktree.lastPathComponent)",
                           wtKey: main ? "wt" : "wt-\(worktree.lastPathComponent)",
                           worktreeName: worktree.lastPathComponent, commit: "c\(snapshots)", tree: "t\(snapshots)")
    }
    func bundle(worktree: URL, snapshot: SnapshotRef, haves: [String]) async throws -> URL {
        bundled.append(worktree)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fd-bundle-\(UUID().uuidString)")
        try Data("bundle".utf8).write(to: file)
        made.append(file)
        return file
    }
}

final class FakeResults: ResultApplying, @unchecked Sendable {
    /// What `apply` answers when conflicts are not allowed (auto) and when they are.
    var autoOutcome: ApplyOutcome = .clean
    var applied: [(commit: String, allowConflicts: Bool)] = []
    var patchText = "diff --git a/x b/x\n"
    /// Whether each call ran off the main thread, as the protocol promises the app.
    var ranOnMain: [Bool] = []
    /// How long `apply` takes, to let a racing replay show itself.
    var applyDelay: UInt64 = 0
    func patch(bundle: URL, commit: String, snapshot: SnapshotRef, worktree: URL) async throws -> String {
        ranOnMain.append(Thread.isMainThread)
        return patchText
    }
    func apply(bundle: URL, commit: String, snapshot: SnapshotRef, worktree: URL, allowConflicts: Bool) async throws -> ApplyOutcome {
        ranOnMain.append(Thread.isMainThread)
        if applyDelay > 0 { try await Task.sleep(nanoseconds: applyDelay) }
        applied.append((commit, allowConflicts))
        return allowConflicts ? .clean : autoOutcome
    }
    func extractArtifacts(tar: URL, into worktree: URL) async throws {}
}

final class FakeConfig: DelegateConfigLoading {
    var config: DelegateConfig?
    var added: [(String, Recipe)] = []
    func load(worktree: URL) throws -> DelegateConfig? { config }
    func add(_ recipe: Recipe, named name: String, worktree: URL) throws { added.append((name, recipe)) }
    func problems(in config: DelegateConfig, hosts: [String]) -> [String] {
        config.recipes.compactMap { name, r in r.host.flatMap { hosts.contains($0) ? nil : "\(name): unknown host \($0)" } }
    }
}

struct FakeWorktrees: WorktreeLocating {
    var root = URL(fileURLWithPath: "/w/proj")
    /// Other repositories, by top level: a directory in one resolves to it. Everything else is
    /// in `root`, as it always was.
    var repos: [String] = []
    /// Directories that are in no git repository.
    var missing: [String] = []
    func locate(cwd: URL) async throws -> (worktree: URL, subdir: String) {
        if missing.contains(cwd.path) { throw CocoaError(.fileNoSuchFile) }
        if let top = repos.first(where: { cwd.path == $0 || cwd.path.hasPrefix($0 + "/") }) {
            return (URL(fileURLWithPath: top), "")
        }
        return (root, "")
    }
    func ignored(_ paths: [String], in worktree: URL) async -> Set<String> { [] }
}

// MARK: - Tests

@MainActor
final class DelegationServiceTests: XCTestCase {
    private var hosts: FakeHosts!
    private var mini: FakeHostLink!
    private var preflight: FakePreflight!
    private var sync: FakeSync!
    private var results: FakeResults!
    private var config: FakeConfig!
    private var service: DelegationService!
    private var waitTimeouts: [TimeInterval] = []
    private let tab = UUID()
    private let otherTab = UUID()
    /// Service directories and registry files this test made under the shared temp directory.
    private var temporaries: [URL] = []
    /// `tempRepo`'s repos; static because it is.
    private static var repos: [URL] = []

    override func setUp() async throws {
        hosts = FakeHosts()
        mini = FakeHostLink(name: "mini")
        hosts.links["mini"] = mini
        preflight = FakePreflight()
        sync = FakeSync()
        results = FakeResults()
        config = FakeConfig()
        makeService(worktrees: FakeWorktrees())
    }

    override func tearDown() async throws {
        service = nil
        for url in temporaries + (sync?.made ?? []) + Self.repos { try? FileManager.default.removeItem(at: url) }
        temporaries = []
        Self.repos = []
    }

    /// A registry file under the temp directory, removed in tearDown.
    private func registryFile() -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fd-reg-\(UUID().uuidString).json")
        temporaries.append(file)
        return file
    }

    private func dependencies(worktrees: any WorktreeLocating = FakeWorktrees()) -> DelegationService.Dependencies {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fd-deleg-\(UUID().uuidString)")
        temporaries.append(directory)
        return .init(
            hosts: hosts, preflight: preflight, snapshots: sync, bundles: sync, results: results,
            config: config, worktrees: worktrees, sessionTitle: { _ in "alpha" },
            // Records the bound; a short one elapses at once, a long one (the 9-minute default)
            // never does within a test, so a wait that should end on its own still can.
            sleep: { [weak self] seconds in
                self?.waitTimeouts.append(seconds)
                if seconds >= 60 { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
            },
            directory: directory,
            replayIdle: 0.05, replayFirstEvent: 0.2)
    }

    private func makeService(worktrees: any WorktreeLocating) {
        service = DelegationService(registry: RunRegistry(file: nil), dependencies: dependencies(worktrees: worktrees))
    }

    /// Sends one request and collects every frame it draws.
    private final class Frames { var all: [ServerFrame] = [] }
    private func send(_ request: DelegateRequest, as caller: ControlCaller? = nil,
                      cancellation: ReplyCancellation? = nil) -> Frames {
        let frames = Frames()
        service.handle(request, caller: caller ?? .session(tab), cid: 1, cancellation: cancellation) { frames.all.append($0) }
        return frames
    }

    private func until(_ what: String = "condition", _ condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    private var terminal: (ServerFrame) -> Bool {
        { frame in
            switch frame {
            case .delegateExit, .err, .ack, .delegateRuns, .delegatePatch, .delegateApplied, .recipes, .recipeCheck,
                 .hostDisk:
                return true
            default: return false
            }
        }
    }

    private func started(_ frames: Frames) async throws -> String {
        try await until("delegateStarted") { frames.all.contains { if case .delegateStarted = $0 { return true }; return false } }
        for frame in frames.all { if case .delegateStarted(_, let s) = frame { return s.runID } }
        return ""
    }

    private func hostRunID() -> String { "h\(mini.nextRun)" }

    /// A run that reaches a host mid-seed asks for its tips only once the seed has ended, so
    /// it sends what the seed lacks rather than the whole history (the 5x first-sync case).
    func testARunWaitsForItsHostsSeedBeforeAskingForTips() async throws {
        let gate = SeedGate()
        var deps = dependencies()
        deps.seedGate = gate
        service = DelegationService(registry: RunRegistry(file: nil), dependencies: deps)
        gate.begin(host: "mini")
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(mini.requests.contains { Self.op($0) == "sync.tips" }, "tips held while the seed runs: \(mini.requests)")
        gate.end(host: "mini")
        _ = try await started(frames)
        XCTAssertEqual(mini.requests.map(Self.op).prefix(3), ["sync.tips", "sync.push", "run.start"])
    }

    func testRunStreamsAndExitsWithRemoteCode() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make", "test"])))
        let id = try await started(frames)
        mini.emit(hostRunID(), .started(runID: hostRunID()))
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("ok\n".utf8)))
        mini.emit(hostRunID(), .output(stream: .stderr, offset: 3, data: Data("warn\n".utf8)))
        mini.emit(hostRunID(), .exited(.code(3)))
        try await until("exit") { frames.all.contains(where: terminal) }

        XCTAssertEqual(frames.all.last, .delegateExit(cid: 1, status: 3))
        XCTAssertTrue(frames.all.contains(.delegateOutput(cid: 1, stream: "stdout", offset: 0, data: Data("ok\n".utf8))))
        XCTAssertTrue(frames.all.contains(.delegateOutput(cid: 1, stream: "stderr", offset: 3, data: Data("warn\n".utf8))))
        // Synced before it started: tips, push, then start, in that order.
        XCTAssertEqual(mini.requests.map(Self.op).prefix(3), ["sync.tips", "sync.push", "run.start"])
        guard case .runStart(_, let spec, let owner, true) = mini.requests[2] else { return XCTFail("\(mini.requests)") }
        XCTAssertEqual(spec.command, "make test")
        XCTAssertEqual(owner, "alpha", "the tab's display title, which the host prints to another tab's agent")
        XCTAssertEqual(service.registry.run(id)?.status, 3)
        XCTAssertEqual(service.registry.run(id)?.state, .exited)
    }

    func testSignalExitIs128PlusN() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["sleep 100"])))
        _ = try await started(frames)
        mini.emit(hostRunID(), .exited(.signal(9)))
        try await until { frames.all.contains(where: terminal) }
        XCTAssertEqual(frames.all.last, .delegateExit(cid: 1, status: 137))
    }

    func testDelegationFailureIs125WithOneLine() async throws {
        let line = "mini: localhost:5432 is held by postgres (pid 812) — try --port 15433:5432 or --port auto:5432"
        preflight.failure = DelegationError(code: "local_port_held", message: line)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        try await until { frames.all.contains(where: terminal) }
        guard case .err(1, "local_port_held", let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
        XCTAssertEqual(message, line, "the preflight's line is final: passed through, never re-prefixed")
        XCTAssertFalse(message.contains("\n"), "one line")
        XCTAssertEqual(frames.all.count, 1)
        XCTAssertTrue(mini.requests.isEmpty, "a failed preflight touches nothing remote")
        XCTAssertEqual(sync.snapshots, 0, "and syncs nothing")

        // An offline host is the directory's §5 line, verbatim.
        let offline = send(.run(WireDelegateRun(cwd: "/w/proj", host: "box", command: ["make"])))
        try await until { offline.all.contains(where: terminal) }
        XCTAssertEqual(offline.all.last, .err(cid: 1, code: "host_offline", message: "box is offline (last seen 4m ago)"))

        // A host error code maps to its §5 line, naming the host and the next step.
        XCTAssertEqual(DelegationService.hostLine(code: "screen_locked", message: "x", host: "mini"),
                       "mini's screen is locked — unlock it, then rerun")
        XCTAssertEqual(DelegationService.hostLine(code: "tree_mismatch", message: "x", host: "mini"),
                       "mini: sync rejected: tree hash mismatch — rerun; if it repeats, flightdeck host prune mini")
        // Only an op the host does not know says to update it; a refusal says why.
        XCTAssertEqual(DelegationService.hostLine(code: "not_implemented", message: "x", host: "mini"),
                       "mini does not support this yet — update Flight Deck on mini")
        XCTAssertEqual(DelegationService.hostLine(code: "unsupported", message: "unknown request", host: "mini"),
                       "mini does not support this yet — update Flight Deck on mini")
        XCTAssertEqual(DelegationService.hostLine(code: "unsupported", message: "subdirectory web is missing", host: "mini"),
                       "mini refused the run: subdirectory web is missing")
    }

    func testLongRecipeDetaches() async throws {
        config.config = DelegateConfig(recipes: ["ui-tests": Recipe(host: "mini", run: "xcodebuild test", long: true)])
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", recipe: "ui-tests")))
        let id = try await started(frames)
        // `delegateStarted` is the terminal frame of a detached stream: nothing follows it.
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(frames.all, [.delegateStarted(cid: 1, WireDelegateStarted(runID: id, host: "mini"))])
        // It is still watched: its end lands in the registry for a later `wait`.
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { self.service.registry.run(id)?.state == .exited }
        let waited = send(.wait(run: id, timeout: nil, from: nil))
        try await until { waited.all.contains(where: terminal) }
        XCTAssertEqual(waited.all.last, .delegateExit(cid: 1, status: 0))
    }

    func testWaitTimeoutIs124RunContinues() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        let waited = send(.wait(run: id, timeout: 5, from: nil))
        try await until { waited.all.contains(where: terminal) }
        guard case .err(1, "wait_timeout", let message?) = waited.all.last else { return XCTFail("\(waited.all)") }
        XCTAssertTrue(message.contains("flightdeck wait \(id)"), message)
        XCTAssertEqual(waitTimeouts, [5])
        XCTAssertEqual(service.registry.run(id)?.state, .running, "only the wait gave up")
        XCTAssertFalse(mini.requests.contains { if case .runCancel = $0 { return true }; return false })

        // The default bound is 9 minutes.
        _ = send(.wait(run: id, timeout: nil, from: nil))
        try await until { self.waitTimeouts.count == 2 }
        XCTAssertEqual(waitTimeouts.last, 540)
    }

    func testWaitResumesFromAnOffsetWithoutRepeating() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("abc".utf8)))
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 3, data: Data("def".utf8)))
        let waited = send(.wait(run: id, timeout: nil, from: 3))
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { waited.all.contains(where: terminal) }
        XCTAssertEqual(waited.all, [.delegateOutput(cid: 1, stream: "stdout", offset: 3, data: Data("def".utf8)),
                                    .delegateExit(cid: 1, status: 0)])
    }

    func testTabCloseDownsServices() async throws {
        preflight.forwards = [PortForward(local: 15432, remote: 5432)]
        let up = send(.up(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["postgres"], ports: ["15432:5432"])))
        let id = try await started(up)
        XCTAssertEqual(up.all.last, .delegateStarted(cid: 1, WireDelegateStarted(
            runID: id, host: "mini", ports: [WirePortBinding(local: 15432, remote: 5432)])))
        XCTAssertNotNil(preflight.reservations.first?.opener, "a service's forwards start serving")
        let other = send(.up(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["redis"])), as: .session(otherTab))
        let otherID = try await started(other)

        service.sessionClosed(tab)
        try await until { self.service.registry.run(id)?.state == .exited }
        XCTAssertTrue(mini.requests.contains(.serviceDown(service: "h1")))
        XCTAssertFalse(mini.requests.contains(.serviceDown(service: "h2")), "another tab's service keeps running")
        XCTAssertEqual(preflight.reservations.first?.released ?? 0 > 0, true, "its forwards are released")
        XCTAssertEqual(service.registry.run(otherID)?.state, .running)
    }

    /// Review Focus 5.
    func testMissingIgnoredFileHint() async throws {
        let repo = try Self.tempRepo(ignored: [".env"], files: [".env", "tracked.txt", "build/out.log"],
                                     gitignore: ".env\nbuild/\n")
        makeService(worktrees: LiveWorktreeLocator())
        // Names an ignored local file that wasn't sent: the hint.
        let failed = send(.run(WireDelegateRun(cwd: repo.path, host: "mini", command: ["make"])))
        _ = try await started(failed)
        mini.emit(hostRunID(), .output(stream: .stderr, offset: 0,
                                       data: Data("Error: ENOENT: no such file or directory, open '/Users/h/ws/checkouts/wt-0/\(repo.lastPathComponent)/.env'\n".utf8)))
        mini.emit(hostRunID(), .exited(.code(1)))
        try await until { failed.all.contains(where: terminal) }
        XCTAssertEqual(failed.all.last, .err(cid: 1, code: "missing_include",
                                             message: "mini: .env is ignored locally and wasn't sent — rerun with --include .env or add it to delegate.toml"))

        // No hint for: a tracked file, a path that doesn't exist here (unignored, and ignored
        // under `build/`, which only the existence check rules out), one that was sent, or a
        // run that succeeded.
        for (stderr, include, code) in [("tracked.txt: missing", [String](), Int32(1)), ("nope.env: missing", [], 1),
                                        ("build/missing.log: missing", [], 1),
                                        (".env: missing", [".env"], 1), (".env: missing", [], 0)] {
            let frames = send(.run(WireDelegateRun(cwd: repo.path, host: "mini", command: ["make"], include: include)))
            _ = try await started(frames)
            mini.emit(hostRunID(), .output(stream: .stderr, offset: 0, data: Data(stderr.utf8)))
            mini.emit(hostRunID(), .exited(.code(code)))
            try await until { frames.all.contains(where: terminal) }
            XCTAssertEqual(frames.all.last, .delegateExit(cid: 1, status: code), "\(stderr) \(include)")
        }
    }

    func testAutoApplyFallsBackToReviewOnConflict() async throws {
        config.config = DelegateConfig(recipes: ["gen": Recipe(host: "mini", run: "make gen", apply: .auto)])
        mini.resultCommit = "res1"
        mini.resultBytes = Data("bundle".utf8)
        results.autoOutcome = .conflicts(["Sources/A.swift"])
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", recipe: "gen")))
        let id = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { frames.all.contains(where: terminal) }

        XCTAssertEqual(results.applied.map(\.allowConflicts), [false], "auto never writes conflict markers")
        XCTAssertTrue(frames.all.contains {
            if case .delegateNotice(_, let m) = $0 { return m.contains("conflict") && m.contains("flightdeck diff \(id)") }
            return false
        }, "\(frames.all)")
        XCTAssertEqual(frames.all.last, .delegateExit(cid: 1, status: 0))
        XCTAssertEqual(service.registry.run(id)?.resultCommit, "res1", "kept for review")

        let diff = send(.diff(run: id))
        try await until { diff.all.contains(where: terminal) }
        XCTAssertEqual(diff.all.last, .delegatePatch(cid: 1, WireDelegatePatch(runID: id, patch: results.patchText)))
        let applied = send(.apply(run: id))
        try await until { applied.all.contains(where: terminal) }
        XCTAssertEqual(applied.all.last, .delegateApplied(cid: 1, WireDelegateApplied(runID: id, conflicts: [])))
        XCTAssertNil(service.registry.run(id)?.resultCommit)
    }

    func testAutoApplyAppliesWhenClean() async throws {
        config.config = DelegateConfig(recipes: ["gen": Recipe(host: "mini", run: "make gen", apply: .auto)])
        mini.resultCommit = "res1"
        mini.resultBytes = Data("bundle".utf8)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", recipe: "gen")))
        let id = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { frames.all.contains(where: terminal) }
        XCTAssertEqual(results.applied.map(\.allowConflicts), [false])
        XCTAssertNil(service.registry.run(id)?.resultCommit)
    }

    /// Ruling 24: the host drops a result only when told, and told only after the bundle is
    /// on this Mac's disk and in the registry, so a transfer cut short is simply fetched again.
    func testAStoredResultIsAckedAndNoResultIsNot() async throws {
        mini.resultCommit = "res1"
        mini.resultBytes = Data("bundle".utf8)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        let id = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { frames.all.contains(where: terminal) }

        guard case .runStart(let ref, _, _, _)? = mini.requests.first(where: { Self.op($0) == "run.start" }) else {
            return XCTFail("\(mini.requests)")
        }
        let ops = mini.requests.map(Self.op)
        XCTAssertEqual(mini.requests.last(where: { Self.op($0) == "run.ack" }),
                       .runAck(runID: hostRunID(), repoRoot: ref.repoRoot))
        XCTAssertLessThan(try XCTUnwrap(ops.firstIndex(of: "run.result")), try XCTUnwrap(ops.firstIndex(of: "run.ack")))
        let stored = try XCTUnwrap(service.registry.run(id)?.resultBundle)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stored)), Data("bundle".utf8))

        // A run that changed nothing has nothing on the host to drop.
        mini.resultCommit = nil
        mini.resultBytes = nil
        let quiet = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["true"])))
        _ = try await started(quiet)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { quiet.all.contains(where: terminal) }
        XCTAssertEqual(mini.requests.filter { Self.op($0) == "run.ack" }.count, 1)
    }

    func testAPatchOverOneMebibyteComesBackAsAFile() async throws {
        results.patchText = String(repeating: "x", count: 1024 * 1024 + 1)
        mini.resultCommit = "res1"
        mini.resultBytes = Data("bundle".utf8)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        let id = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { frames.all.contains(where: terminal) }
        let diff = send(.diff(run: id))
        try await until { diff.all.contains(where: terminal) }
        guard case .delegatePatch(_, let patch) = diff.all.last, let path = patch.patchPath else { return XCTFail("\(diff.all.count)") }
        XCTAssertNil(patch.patch)
        XCTAssertEqual(try String(contentsOfFile: path).count, results.patchText.count)
    }

    func testOnlyOwningSessionSeesItsRuns() async throws {
        let mine = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let myRun = try await started(mine)
        let theirs = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)),
                          as: .session(otherTab))
        let theirRun = try await started(theirs)

        let ps = send(.ps)
        try await until { ps.all.contains(where: terminal) }
        guard case .delegateRuns(_, let rows) = ps.all.last else { return XCTFail() }
        XCTAssertEqual(rows.map(\.runID), [myRun])

        for request in [DelegateRequest.stop(run: theirRun), .wait(run: theirRun, timeout: nil, from: nil),
                        .logs(run: theirRun, follow: false, from: nil), .diff(run: theirRun), .apply(run: theirRun),
                        .down(service: theirRun, cwd: "/w/proj")] {
            let refused = send(request)
            try await until { refused.all.contains(where: terminal) }
            guard case .err(_, "not_found", _) = refused.all.last else { return XCTFail("\(request): \(refused.all)") }
        }
        XCTAssertFalse(mini.requests.contains(.runCancel(runID: "h2")))

        // A human shell sees every tab's runs.
        let human = send(.ps, as: .human)
        try await until { human.all.contains(where: terminal) }
        guard case .delegateRuns(_, let all) = human.all.last else { return XCTFail() }
        XCTAssertEqual(Set(all.map(\.runID)), [myRun, theirRun])
    }

    func testRecipeListAddAndCheck() async throws {
        config.config = DelegateConfig(defaultHost: "mini", include: [".env"],
                                       recipes: ["b": Recipe(host: "nowhere", run: "b"), "a": Recipe(run: "a")],
                                       routes: [Route(match: "xcodebuild test *", recipe: "a")])
        let ls = send(.recipeList(cwd: "/w/proj"))
        try await until { ls.all.contains(where: terminal) }
        guard case .recipes(_, let book) = ls.all.last else { return XCTFail() }
        XCTAssertEqual(book.recipes.map(\.name), ["a", "b"])
        XCTAssertEqual(book.routes, [WireRoute(match: "xcodebuild test *", recipe: "a")])

        let check = send(.recipeCheck(cwd: "/w/proj"))
        try await until { check.all.contains(where: terminal) }
        XCTAssertEqual(check.all.last, .recipeCheck(cid: 1, problems: ["b: unknown host nowhere"]))

        let add = send(.recipeAdd(cwd: "/w/proj", name: "c", recipe: WireRecipe(name: "c", run: "make c", apply: "auto")))
        try await until { add.all.contains(where: terminal) }
        XCTAssertEqual(add.all.last, .ack(cid: 1))
        XCTAssertEqual(config.added.first?.1.apply, .auto)
    }

    /// A routed command runs as written, with the route's recipe supplying the host.
    func testARouteRunsTheArgvWithTheRecipesHost() async throws {
        config.config = DelegateConfig(recipes: ["ui": Recipe(host: "mini", run: "ignored")],
                                       routes: [Route(match: "xcodebuild test *", recipe: "ui")])
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", command: ["xcodebuild", "test", "-scheme", "My App"])))
        _ = try await started(frames)
        guard case .runStart(_, let spec, _, _)? = mini.requests.first(where: { Self.op($0) == "run.start" }) else {
            return XCTFail()
        }
        XCTAssertEqual(spec.command, "xcodebuild test -scheme 'My App'")
    }

    func testCommandComposition() throws {
        XCTAssertEqual(try DelegationService.command(argv: ["make && make test"], recipe: nil, routed: false), "make && make test")
        XCTAssertEqual(try DelegationService.command(argv: ["-only-testing:X Y"], recipe: Recipe(run: "xcodebuild test"), routed: false),
                       "xcodebuild test '-only-testing:X Y'")
        XCTAssertThrowsError(try DelegationService.command(argv: [], recipe: nil, routed: false))
    }

    /// A backslash or quote in a word is written so sh and fish both read it back unchanged.
    func testBackslashesAndQuotesInAWordAreQuotedForEveryShell() throws {
        XCTAssertEqual(try DelegationService.command(argv: ["echo", #"a\\b"#, "it's"], recipe: nil, routed: false),
                       #"echo 'a'\\''\\'b' 'it'\''s'"#)
    }

    /// The positional-words form mirrors `command`: nothing for a single word of shell text, the
    /// whole argv for several, and the recipe's `run` as the prefix of its extra arguments.
    func testPositionalWordsFollowTheCommandComposition() {
        typealias S = DelegationService
        XCTAssertNil(S.positional(argv: ["make && make test"], recipe: nil, routed: false))
        XCTAssertNil(S.positional(argv: [], recipe: Recipe(run: "make"), routed: false))
        let plain = S.positional(argv: ["xcodebuild", "-scheme", #"My\\App"#], recipe: nil, routed: false)
        XCTAssertEqual(plain?.words, ["xcodebuild", "-scheme", #"My\\App"#])
        XCTAssertNil(plain?.prefix)
        let recipe = S.positional(argv: ["one"], recipe: Recipe(run: "xcodebuild test"), routed: false)
        XCTAssertEqual(recipe?.words, ["one"])
        XCTAssertEqual(recipe?.prefix, "xcodebuild test")
        let routed = S.positional(argv: ["xcodebuild", "test"], recipe: Recipe(run: "ignored"), routed: true)
        XCTAssertEqual(routed?.words, ["xcodebuild", "test"], "a routed command is its own argv")
        XCTAssertNil(routed?.prefix)
    }

    // MARK: Fix round 1

    /// A `long` recipe run without `detach` streams to its end: only the request's `detach`
    /// (or `up`) ends a stream on `delegateStarted`, so the app and the CLI can never disagree.
    func testOnlyTheRequestsDetachEndsAStreamOnStarted() async throws {
        config.config = DelegateConfig(recipes: ["ui": Recipe(host: "mini", run: "xcodebuild test", long: true)])
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", recipe: "ui")))
        _ = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(5)))
        try await until { frames.all.contains(where: terminal) }
        XCTAssertEqual(frames.all.last, .delegateExit(cid: 1, status: 5))
    }

    /// `exec` never routes: it runs the argv in the existing checkout, as given.
    func testExecNeverRoutes() async throws {
        config.config = DelegateConfig(defaultHost: "mini",
                                       recipes: ["ui": Recipe(host: "elsewhere", run: "x", long: true)],
                                       routes: [Route(match: "xcodebuild *", recipe: "ui")])
        let frames = send(.exec(WireDelegateRun(cwd: "/w/proj", command: ["xcodebuild", "build"])))
        _ = try await started(frames)
        XCTAssertNil(service.registry.runs.first?.recipe)
        XCTAssertEqual(service.registry.runs.first?.host, "mini")
    }

    // MARK: Companion repos (--include-repo)

    private func companionService(repos: [String] = ["/w/jsengine", "/w/a", "/w/b", "/w/c"], missing: [String] = []) {
        sync.distinctRepos = true
        makeService(worktrees: FakeWorktrees(repos: repos, missing: missing))
    }

    private func ops() -> [String] { mini.requests.map(Self.op) }

    /// The companion is snapshotted and pushed like the main tree, each into its own host store,
    /// before the run starts, and its pin rides in the ref `run.start` carries.
    func testIncludeRepoShipsTheCompanionBeforeTheRunStarts() async throws {
        companionService()
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["mix test"],
                                               includeRepos: ["../jsengine"])))
        let id = try await started(frames)

        XCTAssertEqual(sync.snapshotted.map(\.path), ["/w/proj", "/w/jsengine"])
        XCTAssertEqual(sync.bundled.map(\.path), ["/w/proj", "/w/jsengine"], "each bundle is made from its own repo")
        XCTAssertEqual(ops(), ["sync.tips", "sync.push", "sync.tips", "sync.push", "run.start"])
        XCTAssertEqual(mini.requests[0], .syncTips(repoRoot: "root", wtKey: "wt"))
        XCTAssertEqual(mini.requests[2], .syncTips(repoRoot: "root-jsengine", wtKey: "wt-jsengine"),
                       "against the companion's own store and key")
        guard case .runStart(let ref, _, _, true) = mini.requests[4] else { return XCTFail("\(mini.requests)") }
        XCTAssertEqual(ref.companions.map(\.dest), ["../jsengine"])
        XCTAssertEqual(ref.companions.first?.ref.repoRoot, "root-jsengine")
        let record = try XCTUnwrap(service.registry.run(id))
        XCTAssertEqual(record.includeRepos, [CompanionSource(path: "/w/jsengine", dest: "../jsengine")])
        XCTAssertEqual(record.snapshot?.companions.count, 1)
    }

    /// delegate.toml's, then the recipe's, then the command line's; the same repo and dest twice
    /// is one companion; paths in the file are the worktree's, on the command line the cwd's.
    func testIncludeReposMergeInOrderAndDedupe() async throws {
        companionService()
        config.config = DelegateConfig(defaultHost: "mini", includeRepos: ["../a"],
                                       recipes: ["t": Recipe(run: "mix test", includeRepos: ["../b:vendor/b"])])
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj/sub", recipe: "t", includeRepos: ["../../a", "/w/c"])))
        _ = try await started(frames)
        XCTAssertEqual(sync.snapshotted.map(\.path), ["/w/proj", "/w/a", "/w/b", "/w/c"])
        guard case .runStart(let ref, _, _, _) = mini.requests.last else { return XCTFail("\(mini.requests)") }
        XCTAssertEqual(ref.companions.map(\.dest), ["../a", "vendor/b", "../c"])
    }

    func testTwoReposForOneDestIsAConflict() async throws {
        companionService()
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["x"],
                                               includeRepos: ["../a:../x", "../b:../x"])))
        try await until { frames.all.contains(where: terminal) }
        guard case .err(1, "include_repo_conflict", let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
        XCTAssertTrue(message.contains("../x") && message.contains("/w/a") && message.contains("/w/b"), message)
        XCTAssertTrue(mini.requests.isEmpty)
        XCTAssertEqual(sync.snapshots, 0, "refused before anything is snapshotted")
    }

    func testBadIncludeReposAreRefusedBeforeAnythingIsSent() async throws {
        companionService(missing: ["/w/nowhere"])
        let cases: [(String, String)] = [
            ("../nowhere", "is not in a git repository"),
            (".", "is the worktree being run"),               // resolves to /w/proj
            ("sub/deeper", "is the worktree being run"),      // inside it
            ("../a:../../x", "include-repo ../../x"),         // dest escapes the slot
            ("../a:../proj", "include-repo ../proj"),         // dest is the worktree itself
            ("../a:", "expected <path> or <path>:<dest>"),
        ]
        for (spec, fragment) in cases {
            let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["x"], includeRepos: [spec])))
            try await until("\(spec) refused") { frames.all.contains(where: terminal) }
            guard case .err(1, "invalid_include_repo", let message?) = frames.all.last else { return XCTFail("\(spec): \(frames.all)") }
            XCTAssertTrue(message.contains(fragment), "\(spec): \(message)")
        }
        XCTAssertTrue(mini.requests.isEmpty)
        XCTAssertEqual(sync.snapshots, 0)
    }

    /// `exec` syncs nothing, so a companion could never arrive: the app refuses it for a raw
    /// request too (the CLI refuses it by name before it gets this far).
    func testExecRefusesIncludeRepoAndIgnoresConfiguredOnes() async throws {
        companionService()
        let refused = send(.exec(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["ls"], includeRepos: ["../a"])))
        try await until { refused.all.contains(where: terminal) }
        guard case .err(1, "invalid_include_repo", let message?) = refused.all.last else { return XCTFail("\(refused.all)") }
        XCTAssertTrue(message.contains("exec"), message)
        XCTAssertEqual(sync.snapshots, 0)

        // delegate.toml's include_repos are for runs that sync; exec just runs.
        config.config = DelegateConfig(defaultHost: "mini", includeRepos: ["../a"])
        let plain = send(.exec(WireDelegateRun(cwd: "/w/proj", command: ["ls"])))
        _ = try await started(plain)
        XCTAssertEqual(sync.snapshotted.map(\.path), ["/w/proj"], "exec snapshots only for its workspace identity")
        XCTAssertFalse(ops().contains("sync.push"))
    }

    /// A refusal of the companion's own snapshot (LFS, a dirty submodule) names the repo.
    func testACompanionSnapshotRefusalNamesTheCompanion() async throws {
        companionService()
        sync.failures["/w/jsengine"] = DelegationError(code: "lfs_unsupported", message: "LFS repos are not supported for delegation yet — run it locally")
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["x"], includeRepos: ["../jsengine"])))
        try await until { frames.all.contains(where: terminal) }
        guard case .err(1, "lfs_unsupported", let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
        XCTAssertTrue(message.contains("/w/jsengine"), message)
        XCTAssertFalse(ops().contains("run.start"))
    }

    /// `sync <service>` re-ships the companions the service was started with, as it re-ships
    /// `include`, and the host re-applies the whole ref.
    func testSyncReshipsTheStoredCompanions() async throws {
        companionService()
        let up = send(.up(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["serve"], includeRepos: ["../jsengine:vendor/js"])))
        let id = try await started(up)
        mini.requests.removeAll()
        sync.snapshotted.removeAll()

        let synced = send(.sync(service: id, cwd: "/w/proj"), as: .human)
        try await until { synced.all.contains(where: self.terminal) }
        XCTAssertEqual(synced.all.last, .ack(cid: 1))
        XCTAssertEqual(sync.snapshotted.map(\.path), ["/w/proj", "/w/jsengine"])
        XCTAssertEqual(ops(), ["sync.tips", "sync.push", "sync.tips", "sync.push", "service.sync"])
        guard case .serviceSync(_, let ref) = mini.requests.last else { return XCTFail("\(mini.requests)") }
        XCTAssertEqual(ref.companions.map(\.dest), ["vendor/js"])
    }

    /// A host that predates `include-repo` would drop the pins and run without the repo; the
    /// push refuses first. A live link with no capabilities yet (mid-reconnect) is a retry.
    func testCapabilityRefusal() {
        let inner = SnapshotRef(repoRoot: "r", wtKey: "k", worktreeName: "js", commit: "c", tree: "t")
        let plain = SnapshotRef(repoRoot: "r0", wtKey: "k0", worktreeName: "app", commit: "c0", tree: "t0")
        let pinned = plain.with(companions: [CompanionPin(dest: "../js", ref: inner)])
        let old: Set<HostCapability> = [.run, .sync, .service, .submodules, .runArgv]

        XCTAssertEqual(DelegationService.pushRefusal(pinned, host: "mini", live: true, capabilities: old)?.code,
                       "include_repo_unsupported")
        XCTAssertEqual(DelegationService.pushRefusal(pinned, host: "mini", live: true, capabilities: nil)?.code, "host_unavailable")
        XCTAssertNil(DelegationService.pushRefusal(pinned, host: "mini", live: true, capabilities: old.union([.includeRepo])))
        XCTAssertNil(DelegationService.pushRefusal(plain, host: "mini", live: true, capabilities: old))
        XCTAssertNil(DelegationService.pushRefusal(plain, host: "mini", live: true, capabilities: nil), "nothing to drop")
        XCTAssertNil(DelegationService.pushRefusal(pinned, host: "mini", live: false, capabilities: nil), "a fake has no helloAck: the host decides")
    }

    func testHostLinesForCompanionErrors() {
        XCTAssertEqual(DelegationService.hostLine(code: "include_repo_unsupported", message: "x", host: "mini"),
                       "mini's Flight Deck predates --include-repo — update Flight Deck on mini, or run it locally")
        XCTAssertEqual(DelegationService.hostLine(code: "invalid_include_repo", message: "include-repo ../x: bad", host: "mini"),
                       "mini: include-repo ../x: bad")
        XCTAssertEqual(DelegationService.hostLine(code: "tree_mismatch", message: "the host's checkout of the include-repo at ../js has tree abc, not the snapshot's def; nothing ran", host: "mini"),
                       "mini: the host's checkout of the include-repo at ../js has tree abc, not the snapshot's def; nothing ran",
                       "a mismatch in a companion names it")
    }

    func testApplyWithNoResultSaysSo() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        let id = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { frames.all.contains(where: terminal) }
        let applied = send(.apply(run: id))
        try await until { applied.all.contains(where: terminal) }
        guard case .err(_, "nothing_to_apply", let message?) = applied.all.last else { return XCTFail("\(applied.all)") }
        XCTAssertTrue(message.contains(id), message)
    }

    /// A host line already names the host; it is never prefixed a second time.
    func testAHostLineIsNotPrefixedTwice() async throws {
        mini.failStart = HostLinkError.remote(code: "no_console_user", message: "x")
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        try await until { frames.all.contains(where: terminal) }
        XCTAssertEqual(frames.all.last, .err(cid: 1, code: "no_console_user",
                                             message: "nobody is logged in at mini's console — log in there, then rerun"))
    }

    /// After a relaunch the app has no live watcher; `logs` still replays what the host spooled.
    func testLogsAfterARelaunchReplaysTheSpool() async throws {
        let file = registryFile()
        service = DelegationService(registry: RunRegistry(file: file), dependencies: dependencies())
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("built".utf8)))

        service.registry.flush() // what quitting does
        service = DelegationService(registry: RunRegistry(file: file), dependencies: dependencies())
        let logs = send(.logs(run: id, follow: false, from: nil))
        try await until { logs.all.contains(where: terminal) }
        XCTAssertEqual(logs.all, [.delegateOutput(cid: 1, stream: "stdout", offset: 0, data: Data("built".utf8)), .ack(cid: 1)])
    }

    /// A restarted service stays the tab's, even when a human shell restarts it.
    func testRestartKeepsTheOwner() async throws {
        let up = send(.up(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["db"])))
        let id = try await started(up)
        let restarted = send(.restart(service: id, cwd: "/w/proj"), as: .human)
        try await until { restarted.all.count == 1 }
        XCTAssertEqual(service.registry.runs.last?.owner, tab)
    }

    /// A reattaching `run` (`noTimeout`) waits as long as the run takes: no 540 s, no 124.
    func testAReattachHasNoTimeout() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("ab".utf8)))
        let resumed = send(.wait(run: id, timeout: nil, from: 1, noTimeout: true))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(waitTimeouts.isEmpty, "no timer at all: \(waitTimeouts)")
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { resumed.all.contains(where: terminal) }
        XCTAssertEqual(resumed.all, [.delegateOutput(cid: 1, stream: "stdout", offset: 1, data: Data("b".utf8)),
                                     .delegateExit(cid: 1, status: 0)])
    }

    /// Ruling 18: an attached run, a `wait {from}` and the monitor all subscribe to one run at
    /// once, each from its own offset, and none sees another's bytes.
    func testConcurrentSubscriptionsKeepTheirOwnOffsets() async throws {
        let attached = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        let id = try await started(attached)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("0123".utf8)))
        let late = send(.wait(run: id, timeout: nil, from: 2, noTimeout: true))
        try await until { self.mini.subscribers(self.hostRunID()) == 2 }
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 4, data: Data("45".utf8)))
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { attached.all.contains(where: terminal) && late.all.contains(where: terminal) }
        let bytes = { (frames: Frames) in frames.all.compactMap { frame -> String? in
            if case .delegateOutput(_, _, _, let data) = frame { return String(decoding: data, as: UTF8.self) }
            return nil
        }.joined() }
        XCTAssertEqual(bytes(attached), "012345")
        XCTAssertEqual(bytes(late), "2345")
    }

    func testWaitSurfacesNoticesAndADownedServiceEndsIt() async throws {
        let up = send(.up(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["db"])))
        let id = try await started(up)
        let waited = send(.wait(run: id, timeout: nil, from: nil))
        try await until { self.waitTimeouts.count == 1 }
        mini.emit(hostRunID(), .queued(position: 1, on: .slot, holder: nil))
        try await until { waited.all.count == 1 }
        XCTAssertEqual(waited.all.first, .delegateNotice(cid: 1, message: "waiting for a free checkout on mini"))
        let down = send(.down(service: id, cwd: "/w/proj"))
        try await until { down.all.contains(where: terminal) && waited.all.contains(where: terminal) }
        XCTAssertEqual(waited.all.last, .delegateExit(cid: 1, status: 0))
    }

    /// The hint skips a file under an included directory, and never fires for `exec`, which
    /// sent nothing at all.
    func testHintRespectsDirectoryIncludesAndSkipsExec() async throws {
        let repo = try Self.tempRepo(ignored: [], files: ["config/secrets.json", ".env"], gitignore: "config/\n.env\n")
        makeService(worktrees: LiveWorktreeLocator())
        for request in [DelegateRequest.run(WireDelegateRun(cwd: repo.path, host: "mini", command: ["make"], include: ["config/"])),
                        .exec(WireDelegateRun(cwd: repo.path, host: "mini", command: ["make"]))] {
            let frames = send(request)
            _ = try await started(frames)
            mini.emit(hostRunID(), .output(stream: .stderr, offset: 0, data: Data("open config/secrets.json: missing; .env: exec".utf8)))
            mini.emit(hostRunID(), .exited(.code(1)))
            try await until { frames.all.contains(where: terminal) }
            if case .run = request {
                // config/secrets.json was sent under `config/`; `.env` was not.
                guard case .err(_, "missing_include", let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
                XCTAssertTrue(message.contains(".env is ignored"), message)
            } else {
                XCTAssertEqual(frames.all.last, .delegateExit(cid: 1, status: 1))
            }
        }
    }

    func testSyncWithRestartOnSyncAnswersAsRestartDoes() async throws {
        config.config = DelegateConfig(recipes: ["db": Recipe(host: "mini", run: "postgres", service: true, restartOnSync: true)])
        let up = send(.up(WireDelegateRun(cwd: "/w/proj", recipe: "db")))
        let id = try await started(up)
        let synced = send(.sync(service: id, cwd: "/w/proj"), as: .human)
        try await until { synced.all.count == 1 }
        guard case .delegateStarted(_, let started) = synced.all.last else { return XCTFail("\(synced.all)") }
        XCTAssertNotEqual(started.runID, id)
        XCTAssertEqual(service.registry.run(started.runID)?.owner, tab, "the tab's service, whoever synced it")
    }

    func testResultWorkRunsOffTheMainActor() async throws {
        mini.resultCommit = "res1"
        mini.resultBytes = Data("bundle".utf8)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        let id = try await started(frames)
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until { frames.all.contains(where: terminal) }
        let diff = send(.diff(run: id))
        try await until { diff.all.contains(where: terminal) }
        let applied = send(.apply(run: id))
        try await until { applied.all.contains(where: terminal) }
        // The end-of-run "changed N files" notice reads the patch too, then `diff`, then `apply`.
        XCTAssertEqual(results.ranOnMain, [false, false, false])
    }

    /// A service's forwards open `port.open` channels named for its host run.
    func testAServicesForwardOpensPortChannels() async throws {
        preflight.forwards = [PortForward(local: 15432, remote: 5432)]
        let up = send(.up(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["db"], ports: ["15432:5432"])))
        _ = try await started(up)
        let opener = try XCTUnwrap(preflight.reservations.first?.opener)
        let channel = try await opener(5432).open()
        XCTAssertEqual(mini.requests.last, .portOpen(service: hostRunID(), remote: 5432, channel: channel.id))
    }

    /// Every run still going is watched again at launch, so its end is recorded unasked.
    func testALaunchWatchesRunsStillGoing() async throws {
        let file = registryFile()
        let before = RunRegistry(file: file)
        service = DelegationService(registry: before, dependencies: dependencies())
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        before.flush() // what quitting does
        service = DelegationService(registry: RunRegistry(file: file), dependencies: dependencies())
        mini.emit(hostRunID(), .exited(.code(7)))
        try await until { self.service.registry.run(id)?.status == 7 }
    }

    // MARK: Fix round 2

    /// Three resumes, then the reader goes: no replay outlives its reader, and the host link
    /// is left with the monitor's subscription alone.
    func testResumesLeaveNoReplayRunningOnceTheirReaderIsGone() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("abc".utf8)))
        var readers: [ReplyCancellation] = []
        for from in [Int64(0), 1, 2] {
            let reader = ReplyCancellation()
            readers.append(reader)
            _ = send(.wait(run: id, timeout: nil, from: from, noTimeout: true), cancellation: reader)
        }
        try await until("three replays") { self.service.activeReplays == 3 }
        readers.forEach { $0.cancel() }
        try await until("replays gone") { self.service.activeReplays == 0 && self.mini.subscribers(self.hostRunID()) == 1 }
    }

    /// A resumed run exits only once the run is finished here: its auto-applied changes are in
    /// the worktree first, as they are for the attached run.
    func testAResumedRunExitsAfterItsResultIsApplied() async throws {
        config.config = DelegateConfig(recipes: ["gen": Recipe(host: "mini", run: "make gen", apply: .auto)])
        mini.resultCommit = "res1"
        mini.resultBytes = Data("bundle".utf8)
        results.applyDelay = 100_000_000
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", recipe: "gen", detach: true)))
        let id = try await started(frames)
        let resumed = send(.wait(run: id, timeout: nil, from: 0, noTimeout: true))
        var appliedAtExit: Int?
        mini.emit(hostRunID(), .exited(.code(0)))
        try await until("exit") {
            if appliedAtExit == nil, resumed.all.contains(where: terminal) { appliedAtExit = results.applied.count }
            return appliedAtExit != nil
        }
        XCTAssertEqual(resumed.all.last, .delegateExit(cid: 1, status: 0))
        XCTAssertEqual(appliedAtExit, 1, "the changes were applied before the CLI was told the run ended")
    }

    /// A non-following `logs` stops at the output end it saw when it began, not at whatever
    /// arrives while it replays.
    func testLogsStopsAtTheEndItSawWhenItBegan() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("abc".utf8)))
        // The monitor takes events in order, so once it has taken the `queued` behind "abc",
        // "abc" is in the end `logs` starts from. A sleep here only hoped it had.
        mini.emit(hostRunID(), .queued(position: 1, on: .slot, holder: nil))
        try await until("the monitor took abc") { self.service.registry.run(id)?.state == .queued }
        let logs = send(.logs(run: id, follow: false, from: nil))
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 3, data: Data("def".utf8)))
        try await until { logs.all.contains(where: terminal) }
        XCTAssertEqual(logs.all, [.delegateOutput(cid: 1, stream: "stdout", offset: 0, data: Data("abc".utf8)), .ack(cid: 1)])
    }

    /// A dropped link is never reused: the next request goes to the directory's current one.
    func testADeadLinkIsReplacedFromTheDirectory() async throws {
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.isConnected = false
        let fresh = FakeHostLink(name: "mini")
        hosts.links["mini"] = fresh
        let stopped = send(.stop(run: id))
        try await until { stopped.all.contains(where: terminal) }
        XCTAssertEqual(stopped.all.last, .ack(cid: 1))
        XCTAssertEqual(fresh.requests, [.runCancel(runID: "h1")])
    }

    /// A run that finished before a relaunch: a reattach answers its code at once, rather than
    /// waiting on an end nothing will ever publish.
    func testAReattachToARunThatEndedBeforeARelaunchAnswersAtOnce() async throws {
        let file = registryFile()
        service = DelegationService(registry: RunRegistry(file: file), dependencies: dependencies())
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"], detach: true)))
        let id = try await started(frames)
        mini.emit(hostRunID(), .output(stream: .stdout, offset: 0, data: Data("x".utf8)))
        mini.emit(hostRunID(), .exited(.code(3)))
        try await until { self.service.registry.run(id)?.status == 3 }

        // The relaunched app's link has none of the old events (no mirror, the host's spool
        // gone): nothing will replay the end, so only the record can supply it.
        hosts.links["mini"] = FakeHostLink(name: "mini")
        service.registry.flush() // what quitting does
        service = DelegationService(registry: RunRegistry(file: file), dependencies: dependencies())
        let resumed = send(.wait(run: id, timeout: 600, from: 1))
        try await until { resumed.all.contains(where: terminal) }
        XCTAssertEqual(resumed.all.last, .delegateExit(cid: 1, status: 3))
        XCTAssertEqual(resumed.all.count, 1, "\(resumed.all)")
    }

    // MARK: Cloud hosts (infra)

    /// What `run --on` asks of the cloud machines: `ensureUp` stands one up (and pairs it, as
    /// `InfraService.up` does) by adding its link to the directory.
    @MainActor
    final class FakeInfraUp: InfraUpProviding {
        let hosts: FakeHosts
        var ensured: [String] = []
        var sessions: [UUID] = []
        var costLines: [String: String] = [:]
        var failure: Error?
        init(hosts: FakeHosts) { self.hosts = hosts }
        func ensureUp(name: String, config: InfraConfig, repoRoot: URL, session: UUID, notice: @escaping (String) -> Void) async throws {
            ensured.append(name)
            sessions.append(session)
            notice("tofu init")
            if let failure { throw failure }
            hosts.links[name] = FakeHostLink(name: name)
        }
        func costLine(host: String) -> String? { costLines[host] }
    }

    private let gpuRecipe = InfraConfig(source: .preset("aws-linux"), region: "us-east-1", instanceType: "t3.small",
                                        ttl: .init(seconds: 3600))

    private func withInfra(autoUp: Bool) -> FakeInfraUp {
        var recipe = gpuRecipe
        recipe.autoUp = autoUp
        config.config = DelegateConfig(infra: ["gpu": recipe])
        let infra = FakeInfraUp(hosts: hosts)
        var deps = dependencies()
        deps.infra = infra
        service = DelegationService(registry: RunRegistry(file: nil), dependencies: deps)
        return infra
    }

    private func notices(_ frames: Frames) -> [String] {
        frames.all.compactMap { if case .delegateNotice(_, let message) = $0 { return message }; return nil }
    }

    func testRunOnAutoUpInfraCreatesItFirst() async throws {
        let infra = withInfra(autoUp: true)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])))
        _ = try await started(frames)
        XCTAssertEqual(infra.ensured, ["gpu"])
        XCTAssertEqual(infra.sessions, [tab], "the machine is the asking tab's, for its session budget")
        XCTAssertEqual(Array(notices(frames).prefix(2)), ["creating gpu (aws-linux, t3.small)…", "tofu init"])
        let gpu = try XCTUnwrap(hosts.links["gpu"])
        XCTAssertEqual(gpu.requests.map(Self.op).prefix(3), ["sync.tips", "sync.push", "run.start"],
                       "the run went to the machine it just created")
        XCTAssertTrue(mini.requests.isEmpty)
        // Notices come before the stream starts, so a detached run's CLI still prints them.
        let firstStart = try XCTUnwrap(frames.all.firstIndex { if case .delegateStarted = $0 { return true }; return false })
        XCTAssertTrue(frames.all[..<firstStart].allSatisfy { if case .delegateNotice = $0 { return true }; return false })
    }

    func testAnAutoUpThatFailsEndsTheRunWithItsReason() async throws {
        let infra = withInfra(autoUp: true)
        infra.failure = DelegationError(code: "infra_preflight", message: "budget: over the monthly cap — Settings → Cloud → Budget")
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])))
        try await until { frames.all.contains(where: terminal) }
        XCTAssertEqual(frames.all.last, .err(cid: 1, code: "infra_preflight",
                                             message: "budget: over the monthly cap — Settings → Cloud → Budget"))
        XCTAssertEqual(sync.snapshots, 0)
    }

    func testRunOnAutoUpFromAShellOutsideAnyTabCreatesNothing() async throws {
        let infra = withInfra(autoUp: true)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])), as: .human)
        try await until { frames.all.contains(where: terminal) }
        guard case .err(1, "infra_no_session", let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
        XCTAssertTrue(message.contains("belongs to a Flight Deck session"), message)
        XCTAssertEqual(infra.ensured, [], "no machine without a session to own it")
    }

    func testRunOnInfraWithoutAutoUpSaysHowToCreateIt() async throws {
        let infra = withInfra(autoUp: false)
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])))
        try await until { frames.all.contains(where: terminal) }
        guard case .err(1, _, let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
        XCTAssertTrue(message.contains("flightdeck infra up gpu"), message)
        XCTAssertEqual(infra.ensured, [], "nothing is created without auto_up")
        XCTAssertEqual(sync.snapshots, 0)
    }

    func testAnInfraProviderSetAfterInitAutoUpsTheHost() async throws {
        var recipe = gpuRecipe
        recipe.autoUp = true
        config.config = DelegateConfig(infra: ["gpu": recipe])
        service = DelegationService(registry: RunRegistry(file: nil), dependencies: dependencies())
        let infra = FakeInfraUp(hosts: hosts)
        service.infraProvider = infra
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])))
        _ = try await started(frames)
        XCTAssertEqual(infra.ensured, ["gpu"])
    }

    func testAutoUpWithNoInfraInThisAppSaysSoRatherThanToSetAutoUp() async throws {
        var recipe = gpuRecipe
        recipe.autoUp = true
        config.config = DelegateConfig(infra: ["gpu": recipe])
        service = DelegationService(registry: RunRegistry(file: nil), dependencies: dependencies())
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])))
        try await until { frames.all.contains(where: terminal) }
        guard case .err(1, "unknown_host", let message?) = frames.all.last else { return XCTFail("\(frames.all)") }
        XCTAssertTrue(message.contains("not available in this app"), message)
        XCTAssertFalse(message.contains("set auto_up"), message)
    }

    func testRunOnCloudHostSendsCostNotice() async throws {
        let infra = withInfra(autoUp: false)
        hosts.links["gpu"] = FakeHostLink(name: "gpu")
        infra.costLines["gpu"] = "gpu · t3.small · $0.02/h est. · up 5m · ~$0.00 · TTL 55m · month ~$1.00 of $50"
        let frames = send(.run(WireDelegateRun(cwd: "/w/proj", host: "gpu", command: ["make"])))
        _ = try await started(frames)
        XCTAssertEqual(infra.ensured, [], "already up: nothing to create")
        XCTAssertEqual(frames.all.first, .delegateNotice(cid: 1, message: infra.costLines["gpu"]!))

        // A paired host that is no cloud machine gets no cost line.
        let plain = send(.run(WireDelegateRun(cwd: "/w/proj", host: "mini", command: ["make"])))
        _ = try await started(plain)
        XCTAssertEqual(notices(plain), [])
    }

    // MARK: Helpers

    private static func op(_ request: DelegationRequest) -> String {
        let data = try? JSONEncoder().encode(request)
        let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return object?["op"] as? String ?? "?"
    }

    static func tempRepo(ignored: [String], files: [String], gitignore: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-hint-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try Data(gitignore.utf8).write(to: root.appendingPathComponent(".gitignore"))
        repos.append(root)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        git.arguments = ["git", "init", "-q"]
        git.currentDirectoryURL = root
        // Neither the user's ~/.gitconfig nor their global excludes may decide what this repo
        // ignores: the hint tests assert exactly what `.gitignore` says.
        git.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                           "HOME": root.path, "GIT_CONFIG_GLOBAL": "/dev/null"]
        try git.run()
        git.waitUntilExit()
        return root
    }
}
