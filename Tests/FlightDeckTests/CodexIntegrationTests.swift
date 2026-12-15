// Tests/FlightDeckTests/CodexIntegrationTests.swift
import XCTest
@testable import FlightDeck

/// The one file in this suite that runs a real `codex`. Skipped by default — see
/// `setUpWithError` — so `./scripts/test-unit.sh` stays hermetic and never spawns a process;
/// opt in with `FLIGHT_DECK_CODEX_INTEGRATION=1`.
///
/// It exists because the codex adapter leans on several undocumented behaviours of an
/// experimental, fast-moving binary, none of which the other 708 tests can see because they
/// all talk to a scripted `CodexTransport`:
///
/// 1. **The commit rule** — under `historyMode: "legacy"`, `thread/start` does not persist a
///    thread; `thread/name/set` does. (Under the codex-cli 0.151.0 default, `"paginated"`,
///    naming commits nothing at all — see item 1's test below, and `CodexAdapter`/
///    `SessionStore`, which now pin `"legacy"` in production for exactly this reason.)
///    `testThreadStartAloneDoesNotPersistButNamingCommits` below.
/// 2. **The real termination hook** — every committed test proving `CodexProcessTransport`'s
///    `onTerminate` de-dupes across EOF and `terminationHandler` does so through
///    `simulateEOFForTesting()`/`simulateProcessTerminationForTesting()`, which call the
///    private `terminate()` directly. Nothing proves the real `readabilityHandler`/
///    `terminationHandler` wiring `start()` installs is still connected to it.
///    `testKillingARealAppServerFiresTheTerminationHookAndFailsInFlightRequests` below.
/// 3. **The restore/startCodex-failure heal** — `resumeRestoredCodex` re-attaches a restored
///    tab's watcher when `startCodex()` fails for real. Forces that failure with a fake
///    `codex` shell script ahead of the real one on `PATH` for the duration of the test — a
///    `/bin/sh` stub that only `exit 1`s, needing no installed or logged-in codex at all —
///    rather than depending on any particular real binary misbehaving. See that test's own
///    doc comment for what the heal is actually responsible for and how this test isolates it.
/// 4. **The rollout vocabulary** — `task_started`/`task_complete` are still what a turn looks
///    like in the rollout file `thread/start` named, and a separate process still appends to
///    it after the creating app-server has exited. `rollout.captured.jsonl` records what
///    codex wrote on one day, and no schema exists for that format, so nothing else in the
///    suite would notice a rename.
///    `testARealResumedTurnAppendsTheTurnRecordsToTheRolloutThreadStartNamed` below.
/// 5. **The writer-lock release** — `CodexAdapter.prepare`'s `thread/archive`/
///    `thread/unarchive` pair, issued right after naming, must actually free the thread for
///    a SECOND app-server connection to resume — the exact refusal codex-cli 0.148.0 raises
///    against the TUI, reproduced headlessly via `thread/resume` rather than a pty.
///    `testPrepareReleasesTheWriterLockSoASecondConnectionCanResumeTheThread` below.
/// 6. **The control-socket grant** — `CodexControlAccess`'s flags, which ride on codex's
///    experimental `network_proxy` feature, must still let a sandboxed command reach exactly
///    one unix socket FILE — not a sibling in the same directory — while a direct TCP connect
///    is refused by the seatbelt and an HTTP request through codex's own proxy is denied.
///    `testControlSocketGrantConnectsWithoutOpeningTheInternet` below.
///
/// Every thread a test here creates is deleted by that same test, by the id codex handed
/// back — never by name or recency, which could catch the user's real history. Every
/// app-server spawned here is stopped on every exit path, success or failure, via `defer`.
@MainActor
final class CodexIntegrationTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["FLIGHT_DECK_CODEX_INTEGRATION"] == "1",
            "set FLIGHT_DECK_CODEX_INTEGRATION=1 to run against a real codex"
        )
        CodexTestGuard.testsMayStartCodex = true
    }

    override func tearDownWithError() throws { CodexTestGuard.testsMayStartCodex = false }

    // MARK: - 1. The commit rule

    /// The rule the whole codex adapter is built on, under `historyMode: "legacy"` — the mode
    /// this test pins explicitly on its own `thread/start` call, since it bypasses
    /// `CodexAdapter` and would otherwise fall to codex-cli 0.151.0's default, `"paginated"`,
    /// under which naming commits nothing. If `thread/start` alone ever starts persisting
    /// under `"legacy"`, `CodexAdapter.prepare` can be simplified; if `thread/name/set` ever
    /// stops committing under it, every codex tab silently stops being resumable — and
    /// nothing else in the committed suite would notice either flip. Re-verified against
    /// 0.151.0 with `"legacy"` explicitly set: the rollout is absent immediately after
    /// `thread/start` returns and present the instant `thread/name/set` returns,
    /// deterministically across four consecutive threads.
    func testThreadStartAloneDoesNotPersistButNamingCommits() async throws {
        let transport = CodexProcessTransport()
        try transport.start()
        defer { transport.stop() }
        let rpc = CodexRPC(transport: transport)

        // A dedicated temp directory, not `NSTemporaryDirectory()` itself, so the thread this
        // test creates is attributable to this run specifically.
        let cwd = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: cwd) }

        // The real production handshake, not a hand-rolled `initialize` call — this is what
        // proves `CodexProcessTransport.verifyHandshake` itself, not just the shape of a
        // correct request, actually succeeds against a real `codex app-server`.
        try await CodexProcessTransport.verifyHandshake(rpc)

        // `historyMode: "legacy"` pins this to the mode the commit rule is actually about —
        // see the class doc comment. `CodexAdapter`/`SessionStore` pin the same mode in
        // production; this test bypasses the adapter, so it must set it explicitly.
        let started = try await rpc.request(
            "thread/start", ["cwd": cwd.path, "historyMode": "legacy"]
        )
        let thread = try XCTUnwrap(started["thread"] as? [String: Any])
        let id = try XCTUnwrap(thread["id"] as? String)
        // `thread/start`'s reply already names the rollout file it will eventually write —
        // the commit rule is about whether that path becomes real, not just about the sqlite
        // row, so the negative check below must watch both.
        let rolloutPath = try XCTUnwrap(thread["path"] as? String)

        // Cleanup is id-scoped and runs whether the assertions below pass or throw — a
        // `do`/`catch` rather than `defer`, because deleting needs an `await` and `defer`
        // bodies cannot suspend.
        do {
            // "Even seconds later" is the rule, not "immediately after" — a zero-delay check
            // right after `thread/start` would also pass for a codex that persists on a
            // short async delay. `staysFalse` polls the whole window instead, with the
            // app-server alive throughout, and fails the instant either artifact appears.
            let staysUnpersisted = try await staysFalse(for: 3) {
                try self.threadRowExists(id) || FileManager.default.fileExists(atPath: rolloutPath)
            }
            XCTAssertTrue(staysUnpersisted,
                "thread/start must not persist a row or a rollout file, even seconds later")

            _ = try await rpc.request(
                "thread/name/set", ["threadId": id, "name": "flight-deck integration probe"]
            )
            let committed = try await waitUntil(timeout: 5) {
                try self.threadRowExists(id) && FileManager.default.fileExists(atPath: rolloutPath)
            }
            XCTAssertTrue(committed, "thread/name/set is expected to commit both the row and the rollout file")
        } catch {
            await deleteThreadBestEffort(id, via: rpc)
            throw error
        }
        await deleteThreadBestEffort(id, via: rpc)
    }

    // MARK: - 2. The real termination hook

    /// Kills a real `codex app-server` — not `simulateEOFForTesting()`, not
    /// `simulateProcessTerminationForTesting()` — and checks that `onTerminate` still fires
    /// exactly once and that a request already in flight fails rather than hanging.
    ///
    /// Finding the spawned process's pid without guessing: `CodexProcessTransport` shells out
    /// via `/usr/bin/env codex app-server`, and `env` execs directly into `codex` rather than
    /// forking — so the pid this test process sees as a new child *is* the app-server, and
    /// `ProcessTree().children(of: getpid())` (already exercised by `ProcessTreeTests`) scopes
    /// the search to this test process's own children, not every `codex app-server` that
    /// might be running for some other reason on this machine.
    func testKillingARealAppServerFiresTheTerminationHookAndFailsInFlightRequests() async throws {
        let transport = CodexProcessTransport()
        defer { transport.stop() }
        let rpc = CodexRPC(transport: transport)

        final class TerminationCounter { var count = 0 }
        let counter = TerminationCounter()
        transport.onTerminate = { [weak rpc] in
            counter.count += 1
            rpc?.transportClosed()
        }

        let tree = ProcessTree()
        let before = tree.children(of: getpid())
        try transport.start()

        try await CodexProcessTransport.verifyHandshake(rpc)

        let spawned = tree.children(of: getpid()).subtracting(before)
        guard spawned.count == 1, let pid = spawned.first else {
            XCTFail("expected exactly one new child of this test process after start(), found \(spawned.count)")
            return
        }

        // A real, warmed-up app-server can answer `thread/list` faster than this process can
        // observe it as "in flight" — a prior version of this test raced the reply and was
        // intermittently green for the wrong reason. `SIGSTOP` removes the race outright: a
        // stopped process cannot read its pipe, so it structurally cannot reply before the
        // `SIGKILL` below reaches it, whatever the scheduler does in between. SIGKILL still
        // terminates a stopped process immediately — it is neither blockable nor catchable —
        // so this remains a real, uncooperative kill, not a graceful shutdown.
        kill(pid, SIGSTOP)

        // Registers a real pending continuation in `CodexRPC.pending` — not a fake one — so
        // this test can watch the real `transportClosed()` path resolve it, or hang forever if
        // the hook never reaches it.
        async let inFlight = rpc.request("thread/list", ["archived": false])
        await Task.yield()
        XCTAssertGreaterThan(rpc.pendingCount, 0, "the in-flight request never reached CodexRPC.pending")

        kill(pid, SIGKILL)

        let terminated = try await waitUntil(timeout: 5) { counter.count > 0 }
        XCTAssertTrue(terminated, "onTerminate never fired after the app-server was killed for real")
        XCTAssertEqual(counter.count, 1,
            "onTerminate must fire exactly once even though a real kill can produce both EOF and terminationHandler")

        do {
            _ = try await inFlight
            XCTFail("expected the in-flight request to fail once the process died, not resolve")
        } catch {
            // Any throw is the point: `rpc?.transportClosed()` from the real hook is what
            // rejects this, rather than it hanging until XCTest's own timeout kills the run.
        }
    }

    // MARK: - 3. The restore/startCodex-failure heal

    /// `SessionStore.startCodex()` is private, and every other store in this suite reaches
    /// codex through `overrideAdapter`, which answers `preparedAdapter` before `startCodex()`
    /// is ever called. So nothing else has ever driven a real `startCodex()` failure through
    /// `resumeRestoredCodex`'s re-attach heal (`stopWatching`/`startWatching`, taken exactly
    /// when `preparedAdapter` throws).
    ///
    /// It is also the only test of the fully degraded restore: the heal is stage 1 of
    /// `resumeRestoredCodex`, and the `reconcileCodexPins` pass in stage 2 is stopped by the
    /// same dead app-server — so the pin below survives untouched and is what stage 3 types.
    ///
    /// This used to force that failure for free: `CodexProcessTransport.verifyHandshake` sent
    /// `initialize` with `rpc.request("initialize", [:])`, which real codex rejected outright
    /// (`-32600 missing field 'params'`), so `startCodex()` failed every time against a real
    /// `codex` with no fault injection needed. That was a genuine bug — see this task's
    /// report — and it is now fixed, which means this test needs a real failure of its own to
    /// exercise the heal. It gets one the same way: through the real `CodexVersionProbe.check`
    /// code path, spawning a real (if substitute) process via `/usr/bin/env` — not by stubbing
    /// anything inside `SessionStore` or `CodexProcessTransport`. A fake `codex` on `PATH`
    /// that exits non-zero on `--version` makes `startCodex()` throw
    /// `AgentLaunchError.notInstalled` for exactly the reason a user with a broken PATH would
    /// see it: nothing about the heal's own logic is contrived, only which real codepath trips
    /// it.
    func testARestoredCodexTabReattachesAfterAStartCodexFailure() async throws {
        let tabID = UUID()
        let existing = UUID()
        let cwd = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: cwd) }

        // A fake `codex` that fails `--version`, ahead of the real one on `PATH` for the
        // duration of this test only. `/usr/bin/env codex …` — what both `CodexVersionProbe`
        // and `CodexProcessTransport` shell out through — resolves against `PATH` exactly like
        // a shell would, so this reaches the real spawn-and-parse code without touching
        // `SessionStore` or the transport at all.
        let fakeCodexDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: fakeCodexDir) }
        let fakeCodex = fakeCodexDir.appendingPathComponent("codex")
        try "#!/bin/sh\nexit 1\n".write(to: fakeCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)
        let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", "\(fakeCodexDir.path):\(originalPath)", 1)
        defer { setenv("PATH", originalPath, 1) }

        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: tabID,
                title: "restored",
                workingDirectory: cwd.path,
                pinnedConversationID: existing,
                agent: .codex,
                transcriptPath: "/does/not/exist.jsonl"
            )],
            selectedSessionID: tabID,
            sessionCounter: 1
        )

        // `provider: nil` deliberately: this test needs no real terminal surface, only the
        // store's own bookkeeping around the stack and the attachment.
        let store = SessionStore(provider: nil, persistence: persistence)
        let injector = SpyInjector()
        store.injectorOverride = injector
        // Set before anything builds the codex stack, or the runtime captures the real
        // `~/.codex/session_index.jsonl` instead and this test reads the user's live state.
        let indexDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: indexDir) }
        let index = indexDir.appendingPathComponent("session_index.jsonl")
        FileManager.default.createFile(atPath: index.path, contents: Data())
        store.codexIndexURLOverride = index

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        XCTAssertTrue(store.hasCodexStackForTesting,
            "insertSession's own startWatching should have built the lazy, unstarted stack")

        await store.codexRestoreTask?.value

        XCTAssertEqual(store.codexServerRequestsForTesting, 1,
            "resumeRestoredCodex must have asked preparedAdapter for a real, started app-server")
        XCTAssertTrue(store.hasCodexStackForTesting,
            "the heal must rebuild a stack for the tab's runtime to watch, even though " +
            "startCodex() failed for real and tore the first one down")
        XCTAssertEqual(store.pinnedConversationID(of: tabID), existing,
            "a failed startCodex() must fall back to the pinned thread rather than inventing a new one")
        XCTAssertEqual(injector.sent, ["codex resume \(existing.uuidString.lowercased())"])

        // The assertions above hold whether or not the heal exists: `hasCodexStackForTesting`
        // above flips true from `resumeRestoredCodex`'s own `self.adapter(for: instance)`
        // fallback line — reached before the heal ever runs — and the pin/injector checks
        // only prove `startCodex()` failed and the tab degraded to its pin, not that anything
        // got re-attached. What the heal is actually responsible for is which *runtime
        // instance* holds this tab's attachment: a `CodexRuntime` registers each attached tab
        // with its own private, per-instance name watcher, so a rename only reaches this tab
        // if `.attach()` was called on the exact runtime object `store.runtime(for: .codex)`
        // returns now. `stopWatching`/`startWatching` in the heal is what makes that call;
        // without it, this tab's attachment is still the one `insertSession`'s original
        // `startWatching` made, against a runtime `startCodex()`'s failure already tore down
        // — an orphaned object whose watchers nothing reads. Deleting the heal block and
        // re-running this test confirms exactly that: this assertion goes red while every
        // assertion above it stays green.
        let currentRuntime = try XCTUnwrap(store.runtime(for: .codex, account: nil) as? CodexRuntime,
            "codex's runtime is always a CodexRuntime; draining its watchers below is how a "
            + "real rename reaches it, which is not part of the shared AgentRuntime protocol")
        // Prime, then append: the name watcher starts at end of file, so a line already
        // present when it attached is history rather than news.
        currentRuntime.drainForTesting()
        let line = #"{"id":"\#(existing.uuidString.lowercased())","thread_name":"post-heal-rename"}"# + "\n"
        let handle = try FileHandle(forWritingTo: index)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
        try handle.close()
        currentRuntime.drainForTesting()
        let renamedTab = store.repos.flatMap(\.sessions).first { $0.id == tabID }
        XCTAssertEqual(renamedTab?.title, "post-heal-rename",
            "a rename line delivered on the current runtime's name watcher must still reach " +
            "this tab — true only if the heal re-attached it there")
    }

    // MARK: - 4. The rollout vocabulary

    /// The one test that can catch codex renaming the records this app reads.
    ///
    /// It pins two things at once, and both are load-bearing:
    ///
    /// 1. **A separate process appends to the rollout `thread/start` named.** This is the
    ///    fact the entire observation design rests on — our app-server does not have to be
    ///    the one that runs the turn.
    /// 2. **`task_started` and `task_complete` are still what a turn looks like.**
    ///    `rollout.captured.jsonl` records what codex wrote on one day, and no schema exists
    ///    for that format, so nothing else in the suite would notice a rename. The failure
    ///    mode without this test is silent: codex tabs simply stop moving.
    ///
    /// What this test does **not** prove: that a *live* app-server's rollout is externally
    /// appended to. The transport is stopped (see the `transport.stop()` call below) before
    /// `codex exec resume` runs, because codex-cli 0.148.0 refuses to resume a thread while
    /// the app-server that created it still holds a writer lock on it. So what this test
    /// actually pins is "a rollout survives its creator, and a separate process can still
    /// append to it" — not "a separate process can append to a rollout while the original
    /// app-server is still attached." See the comment at `transport.stop()` below for the
    /// writer-lock details, including a note on why this may also affect production.
    ///
    /// Everything happens under an isolated `CODEX_HOME` in a temp directory, so no thread
    /// cleanup is needed — the whole home is deleted — and the user's real codex history is
    /// neither read nor written.
    func testARealResumedTurnAppendsTheTurnRecordsToTheRolloutThreadStartNamed() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cwd = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // Trusted in THIS home only. Without it `codex exec` refuses the directory, and the
        // TUI would raise a modal — neither of which a committed test may provoke.
        try """
        [projects."\(cwd.path)"]
        trust_level = "trusted"
        """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let auth = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: auth.path),
                          "needs a logged-in codex: ~/.codex/auth.json")
        try FileManager.default.copyItem(at: auth, to: home.appendingPathComponent("auth.json"))

        let transport = CodexProcessTransport(home: home)
        try transport.start()
        defer { transport.stop() }
        let rpc = CodexRPC(transport: transport)
        try await CodexProcessTransport.verifyHandshake(rpc)

        // `historyMode: "legacy"` — same reason as in item 1's test above: this call bypasses
        // `CodexAdapter`, so it must pin the mode itself, and under codex-cli 0.151.0's
        // default, `"paginated"`, the rollout below is never written at all.
        let started = try await rpc.request(
            "thread/start", ["cwd": cwd.path, "historyMode": "legacy"]
        )
        let thread = try XCTUnwrap(started["thread"] as? [String: Any])
        let id = try XCTUnwrap(thread["id"] as? String)
        let rollout = URL(fileURLWithPath: try XCTUnwrap(thread["path"] as? String))
        // Naming commits the thread under `"legacy"`. An unnamed one cannot be resumed at
        // all — see `testThreadStartAloneDoesNotPersistButNamingCommits` above.
        _ = try await rpc.request("thread/name/set", ["threadId": id, "name": "rollout vocabulary"])
        // Our own app-server holds an exclusive writer lock on the thread it just created.
        // codex-cli 0.148.0 refuses `thread/resume` — and the interactive `codex resume <id>`
        // TUI, which is what `CodexAdapter.launchCommand` spawns in production — while that
        // lock is held, failing with:
        //
        //     Error: thread/resume: thread/resume failed: thread <id> already has an active
        //     writer (code -32600)
        //
        // `thread/unsubscribe` was tried as a release mechanism and does NOT work: it answers
        // `{"status":"unsubscribed"}` but the lock stays held regardless. The only release
        // observed is the app-server process actually exiting — which is why this test stops
        // the transport here, rather than only in the `defer` below: it is what lets a
        // SEPARATE `codex exec resume` process pick the thread back up at all. `stop()` is
        // idempotent, so the deferred call after it is still safe.
        //
        // PRODUCTION NOTE: this lock is real in production too, but `CodexAdapter.prepare`
        // already releases it — right after naming, it issues `thread/archive` then
        // `thread/unarchive` on this same connection, which frees the thread before
        // `launchCommand` ever spawns the interactive `codex resume <id>` TUI. See the
        // comment at that call site, and item 5 in this file's class-level doc comment for
        // `testPrepareReleasesTheWriterLockSoASecondConnectionCanResumeTheThread`, which
        // proves the release headlessly against a second app-server connection.
        //
        // This test still stops the transport here, rather than only in the `defer` below,
        // for a different reason that remains true regardless: its whole point is that a
        // genuinely SEPARATE process — not a second connection off this same app-server —
        // still appends `task_started`/`task_complete` to the rollout `thread/start` named.
        // Going through `CodexAdapter.prepare`'s archive/unarchive round trip here would
        // prove nothing about that; only the app-server actually exiting does.
        transport.stop()

        var seen: [AgentEvent] = []
        let watcher = try CodexRolloutWatcher(url: rollout, conversationID: XCTUnwrap(UUID(uuidString: id))) {
            seen.append($0)
        }
        watcher.drain() // prime past the session_meta header

        let codex = Process()
        codex.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        codex.arguments = ["codex", "exec", "resume", "--skip-git-repo-check", id,
                           "Reply with exactly the word: ok"]
        codex.currentDirectoryURL = cwd
        codex.environment = ProcessInfo.processInfo.environment
            .merging(["CODEX_HOME": home.path]) { _, override in override }
        codex.standardOutput = FileHandle.nullDevice
        codex.standardError = FileHandle.nullDevice
        try codex.run()
        codex.waitUntilExit()
        XCTAssertEqual(codex.terminationStatus, 0, "codex exec resume failed")

        watcher.drain()
        XCTAssertEqual(seen, [.lifecycle(.live), .activity(.busy), .activity(.idle), .turnEnded],
                       "a turn run by a process our app-server does not own must still append "
                       + "task_started then task_complete to the rollout it named; if this "
                       + "fails, every codex tab has silently stopped moving")
    }

    // MARK: - 5. The writer-lock release

    /// The fix for the launch-blocking defect: on codex-cli 0.148.0, the app-server that
    /// creates a thread holds a writer lock on it, and `codex resume <id>` — what
    /// `CodexAdapter.launchCommand` spawns in a pty — refuses with `thread/resume failed:
    /// thread <id> already has an active writer (code -32600)` while that lock is held.
    /// `testARealResumedTurnAppendsTheTurnRecordsToTheRolloutThreadStartNamed` above works
    /// around exactly this by stopping the app-server outright, which production never does.
    ///
    /// This test proves the actual fix instead: `CodexAdapter.prepare` now issues
    /// `thread/archive` then `thread/unarchive` right after naming, and that round trip must
    /// release the lock while the FIRST app-server stays alive — reproduced headlessly with
    /// a second `thread/resume` from a SECOND app-server connection, which is exactly the
    /// refusal the TUI hits, without needing a pty or provoking a modal.
    func testPrepareReleasesTheWriterLockSoASecondConnectionCanResumeTheThread() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cwd = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // Trusted in THIS home only. Without it `codex resume` refuses the directory with a
        // prompt that has no headless answer.
        try """
        [projects."\(cwd.path)"]
        trust_level = "trusted"
        """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let auth = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: auth.path),
                          "needs a logged-in codex: ~/.codex/auth.json")
        try FileManager.default.copyItem(at: auth, to: home.appendingPathComponent("auth.json"))

        // The FIRST app-server: the one whose `CodexAdapter.prepare` creates, names, and
        // must un-stick the thread. Left running for the whole test — proving the release
        // works without it exiting is the entire point.
        let creator = CodexProcessTransport(home: home)
        try creator.start()
        defer { creator.stop() }
        let creatorRPC = CodexRPC(transport: creator)
        try await CodexProcessTransport.verifyHandshake(creatorRPC)

        // `historyMode: "legacy"` set by hand, matching what `SessionStore.startCodex` sets
        // from the probed codex version in production. This test deliberately bypasses
        // `SessionStore` — it needs two independent app-server connections to the same
        // thread, which `SessionStore` has no path for — so a directly-constructed
        // `CodexAdapter` does not get the mode for free the way a real tab does. Without
        // this, `prepare` sends no `historyMode`, codex-cli 0.151.0 defaults to `paginated`,
        // no rollout is ever written, and `prepare`'s own post-naming guard throws
        // `AgentLaunchError.prepareFailed` before this test ever reaches `thread/resume`.
        let adapter = CodexAdapter(rpc: creatorRPC, historyMode: "legacy")
        let session = Session(title: "writer-lock probe", workingDirectory: cwd.path)
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
        let id = binding.conversationID.uuidString.lowercased()

        // The SECOND app-server: a fresh connection that never created this thread, standing
        // in for the `codex resume <id>` TUI production spawns in its own pty. If the writer
        // lock were still held, this fails with the exact error quoted above.
        let resumer = CodexProcessTransport(home: home)
        try resumer.start()
        defer { resumer.stop() }
        let resumerRPC = CodexRPC(transport: resumer)
        try await CodexProcessTransport.verifyHandshake(resumerRPC)

        _ = try await resumerRPC.request("thread/resume", ["threadId": id])
        // No assertion beyond "did not throw": a successful `thread/resume` IS the proof.
        // Before this fix, `creator`'s own `thread/start` writer lock made this call fail
        // every time, with `creator` still alive exactly as it is here.
    }

    /// Sidebar → codex, through the real `SessionStore.rename` against a real app-server.
    ///
    /// `CodexRenameTests` already pins this path with a scripted transport, and it passes — so
    /// if a rename still does not reach codex in production, the divergence is in something a
    /// stub cannot model: the real request/response round trip, or a transport that is not
    /// actually running behind the adapter the store hands back. This is the test that can
    /// tell those apart, because it asserts against what codex itself reports rather than
    /// against what we sent.
    func testRenamingThroughTheStoreReachesCodexsOwnThreadName() async throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cwd = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        try """
        [projects."\(cwd.path)"]
        trust_level = "trusted"
        """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let auth = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: auth.path),
                          "needs a logged-in codex: ~/.codex/auth.json")
        try FileManager.default.copyItem(at: auth, to: home.appendingPathComponent("auth.json"))

        let transport = CodexProcessTransport(home: home)
        try transport.start()
        defer { transport.stop() }
        let rpc = CodexRPC(transport: transport)
        try await CodexProcessTransport.verifyHandshake(rpc)

        // Same reason as the writer-lock test above: a directly-constructed adapter does not
        // get `historyMode` from `SessionStore.startCodex`, so it must be set by hand or
        // `prepare` fails its own history-contract guard before this test starts.
        let adapter = CodexAdapter(rpc: rpc, historyMode: "legacy")

        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = cwd
        store.codexIndexURLOverride = home.appendingPathComponent("session_index.jsonl")
        store.overrideAdapter(adapter, for: .codex, account: nil)

        let result = await store.createSession(agent: .codex, in: cwd.path)
        guard case .success(let tabID) = result else {
            return XCTFail("codex tab creation failed: \(result)")
        }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == tabID })
        let threadID = tab.pinnedConversationID.uuidString.lowercased()

        XCTAssertTrue(store.rename(tabID, to: "renamed through the store"))

        // The rename arm is `Task { … }`, so poll codex rather than assume it has landed.
        // Asking codex is the whole point: asserting on what we sent would prove nothing a
        // stub has not already proven.
        var reported: String?
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let read = try await rpc.request("thread/read", ["threadId": threadID])
            reported = (read["thread"] as? [String: Any])?["name"] as? String
            if reported == "renamed through the store" { break }
        }

        XCTAssertEqual(reported, "renamed through the store",
                       "the sidebar's rename must reach codex's own thread name")

        _ = try? await rpc.request("thread/archive", ["threadId": threadID])
    }

    // MARK: - 6. The control-socket grant

    /// `CodexControlAccess` rests on an EXPERIMENTAL codex feature (`network_proxy`) and on the
    /// shape of a permissions profile no codex document promises to keep. If a codex update
    /// renames the feature, drops `network.unix_sockets`, or stops honouring it, every codex
    /// tab silently loses `flightdeck` (the CLI exits 77) and nothing hermetic can notice,
    /// because the unit suite only ever sees the argv we build. This runs that exact argv
    /// through `codex sandbox`, which applies the same seatbelt profile a codex tab's tool
    /// calls get, and asserts five things:
    ///
    /// 1. **Control:** without the grant, the default `:workspace` profile refuses the socket.
    ///    Without this, a codex that allowed every unix socket by default would make the grant
    ///    look like it works when it no longer does anything.
    /// 2. **The grant reaches the socket:** a sandboxed client connects and gets its echo back.
    /// 3. **The grant reaches ONLY that socket:** a second socket, `other.sock`, in the same
    ///    directory is refused with EPERM. codex turns each `unix_sockets` key into a seatbelt
    ///    `(subpath <key>)`, so a directory key would open every socket beside the control
    ///    socket — in the real state dir that includes `answer-trigger.sock`, which is
    ///    unauthenticated and can press Return in any tab.
    /// 4. **No direct egress:** a TCP connect to 1.1.1.1:443 fails with the seatbelt's own
    ///    `Operation not permitted` (EPERM). Any other failure — a timeout, no route — is what
    ///    an offline Mac produces too, so it proves nothing about the sandbox and must not pass.
    /// 5. **No egress through the proxy:** codex points the child's `http_proxy` and friends at
    ///    its own managed proxy, which is the route a proxy-aware tool actually takes. An HTTP
    ///    request through it must be denied (403, a proxy error or a refusal), never a 200.
    ///    The whole reason for the proxy route over `danger-full-access` is that it opens one
    ///    socket and nothing else; if 4 or 5 ever let traffic out, the grant is wider than its
    ///    documentation claims.
    ///
    /// No model turn: `codex sandbox` runs a local command, so this costs no tokens.
    func testControlSocketGrantConnectsWithoutOpeningTheInternet() throws {
        // `/tmp`, not `NSTemporaryDirectory()`: a unix socket path is capped at 104 bytes on
        // macOS, and the per-user temp dir plus a UUID leaves too little room.
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("fdcx-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appendingPathComponent("control.sock")
        // A sibling of the control socket, standing in for `answer-trigger.sock` and every
        // other socket that shares Flight Deck's state directory.
        let other = dir.appendingPathComponent("other.sock")

        // Stands in for Flight Deck's sockets. An echo is enough: the sandbox decides at
        // `connect()`, before any protocol byte, so what the server speaks does not matter.
        // One process serves every path given, one thread per socket.
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", "-c", """
        import socket, sys, threading, time
        def serve(path):
            s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen(8)
            while True:
                c, _ = s.accept(); c.sendall(c.recv(64)); c.close()
        for path in sys.argv[1:]:
            threading.Thread(target=serve, args=(path,), daemon=True).start()
        while True:
            time.sleep(60)
        """, socket.path, other.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }

        let bothBound = { [socket, other] in
            FileManager.default.fileExists(atPath: socket.path)
                && FileManager.default.fileExists(atPath: other.path)
        }
        let listening = bothBound() || waitSynchronously(timeout: 5, bothBound)
        XCTAssertTrue(listening, "the echo server never bound \(socket.path) and \(other.path)")
        guard listening else { return }

        // Each script prints a marker and exits 0 whatever the outcome, so a result the test
        // does not recognise (python missing, codex refusing the flags) cannot be mistaken for
        // "blocked" — only the exact marker counts.
        let client = """
        import socket, sys
        s = socket.socket(socket.AF_UNIX); s.settimeout(4)
        try:
            s.connect(sys.argv[1]); s.sendall(b"ping")
            print("CONNECTED" if s.recv(16) == b"ping" else "WRONG-ECHO")
        except OSError as e:
            print("REFUSED", e)
        """
        // Prints the errno so the assertion can demand EPERM specifically: the seatbelt refuses
        // a connect with EPERM, while an offline Mac times out or has no route.
        let netCheck = """
        import socket
        try:
            socket.create_connection(("1.1.1.1", 443), timeout=4); print("INTERNET-OPEN")
        except OSError as e:
            print("INTERNET-BLOCKED errno=%s %s" % (e.errno, e))
        """
        // Goes through whatever proxy codex injected, via urllib's default env-proxy handling
        // (`http_proxy`). Prints the proxy variables it saw on one line, then exactly one
        // outcome marker on the last line. A 403 from the proxy arrives as an `HTTPError`,
        // which is an `OSError` subclass, so it lands in the DENIED branch with its status.
        let proxyCheck = """
        import os, urllib.request, urllib.error
        print("PROXY-VARS", " ".join(sorted("%s=%s" % (k, v) for k, v in os.environ.items()
                                            if "proxy" in k.lower())) or "<none>")
        try:
            r = urllib.request.urlopen("http://example.com", timeout=8)
            print("PROXY-ALLOWED status=%s" % r.status)
        except urllib.error.HTTPError as e:
            print("PROXY-DENIED http=%s %s" % (e.code, e.reason))
        except OSError as e:
            print("PROXY-DENIED error=%s" % e)
        """

        let control = try runCodexSandbox(profile: ":workspace", grant: [], cwd: dir,
                                          command: ["python3", "-c", client, socket.path])
        XCTAssertTrue(control.stdout.hasPrefix("REFUSED"),
                      "without the grant the default sandbox must refuse the socket, or this test "
                      + "proves nothing about the grant: \(control)")

        let grant = CodexControlAccess.launchArguments(socket: socket, options: CodexThreadOptions())
        XCTAssertFalse(grant.isEmpty, "no sandbox chosen and a socket given: the grant must be built")

        let reached = try runCodexSandbox(profile: "flightdeck", grant: grant, cwd: dir,
                                          command: ["python3", "-c", client, socket.path])
        XCTAssertEqual(reached.stdout, "CONNECTED",
                       "codex no longer honours the network_proxy unix-socket grant; every codex "
                       + "tab's flightdeck now exits 77 (see docs/FOLLOWUPS.md): \(reached)")

        let sibling = try runCodexSandbox(profile: "flightdeck", grant: grant, cwd: dir,
                                          command: ["python3", "-c", client, other.path])
        XCTAssertTrue(sibling.stdout.hasPrefix("REFUSED") && sibling.stdout.contains("Operation not permitted"),
                      "the grant reached a SECOND socket beside the control socket — it must name "
                      + "the socket file, or answer-trigger.sock is open to every codex tool call: \(sibling)")

        let internet = try runCodexSandbox(profile: "flightdeck", grant: grant, cwd: dir,
                                           command: ["python3", "-c", netCheck])
        XCTAssertTrue(internet.stdout.hasPrefix("INTERNET-BLOCKED errno=1 ")
                        && internet.stdout.contains("Operation not permitted"),
                      "a direct TCP connect must be refused by the SEATBELT (EPERM); any other "
                      + "outcome is either open egress or an offline Mac, and neither proves the "
                      + "grant stays narrow: \(internet)")

        let proxied = try runCodexSandbox(profile: "flightdeck", grant: grant, cwd: dir,
                                          command: ["python3", "-c", proxyCheck])
        // Printed so a live run's log records which proxy variables codex injected.
        print("control-socket guard, proxy check: \(proxied)")
        let proxyOutcome = proxied.stdout.split(separator: "\n").last.map(String.init) ?? ""
        XCTAssertTrue(proxied.stdout.hasPrefix("PROXY-VARS ") && proxyOutcome.hasPrefix("PROXY-DENIED"),
                      "an HTTP request through codex's own proxy must be denied, never answered: "
                      + "\(proxied)")
    }

    // MARK: - Test doubles

    private final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    /// Records what would have been typed at the restored tab's shell.
    private final class SpyInjector: TextInjecting {
        var sent: [String] = []
        var returns = 0
        func sendText(_ text: String) { sent.append(text) }
        func sendReturn() { returns += 1 }
        func sendKillLine() {}
        func sendYank() {}
        func sendArrowDown() {}
        func sendArrowUp() {}
        func sendTab() {}
        func sendEscape() {}
        func sendCharacterKey(_ character: Character) {}
        func sendControlKey(_ letter: Character) {}
        func readViewport() -> String? { nil }
    }

    // MARK: - Helpers

    /// A directory unique to this test run, so a thread created inside it is attributable —
    /// never `NSTemporaryDirectory()` itself, which every process on the machine shares.
    private func makeTempDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("flight-deck-codex-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Thrown by `threadRowExists` instead of reading either failure as "no row found" — see
    /// that method's doc comment for why conflating them would be the wrong default.
    private enum ThreadProbeError: Error, CustomStringConvertible {
        case invalidID(String)
        case queryFailed(status: Int32, stderr: String)

        var description: String {
            switch self {
            case .invalidID(let id): return "refusing to build SQL from a non-UUID id: \(id)"
            case .queryFailed(let status, let stderr): return "sqlite3 exited \(status): \(stderr)"
            }
        }
    }

    /// Reads codex's own state store directly — the ground truth the whole commit rule
    /// (under `historyMode: "legacy"`) is about — rather than asking codex about itself,
    /// which would only prove the app-server's in-memory view agrees with itself.
    ///
    /// A non-zero `sqlite3` exit — a missing db, a renamed `state_6.sqlite`, an absent
    /// `threads` table on some future codex — throws rather than reading as "no row found":
    /// treating "the probe looked at nothing" the same as "the probe looked and found
    /// nothing" is exactly how this file would go quiet the moment codex changes underneath
    /// it, instead of failing loudly the way a broken probe should.
    private func threadRowExists(_ id: String) throws -> Bool {
        // The one construct here by which a hostile value could reach the user's real
        // database. Unreachable in practice — codex mints UUIDs — but cheap to close.
        guard UUID(uuidString: id) != nil else { throw ThreadProbeError.invalidID(id) }

        let db = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/state_5.sqlite").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db, "select count(*) from threads where id='\(id)';"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ThreadProbeError.queryFailed(status: p.terminationStatus, stderr: errText)
        }
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Id-scoped, best-effort removal of a thread this test itself created — the only kind of
    /// cleanup this file performs. `thread/delete` also removes the rollout `.jsonl`, verified
    /// directly against a real app-server. Bounded the same way `verifyHandshake` is: a
    /// cleanup call that hangs must not hang the test that made it.
    private func deleteThreadBestEffort(_ id: String, via rpc: CodexRPC, timeoutSeconds: Double = 5) async {
        _ = try? await withThrowingTaskGroup(of: [String: Any].self) { group -> [String: Any] in
            group.addTask { try await rpc.request("thread/delete", ["threadId": id]) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw CodexRPCError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CodexRPCError.timeout }
            return result
        }

        // Logged, not asserted: a cleanup failure must not fail the test it is cleaning up
        // after, but going unnoticed is how a committed thread ends up stuck in the user's
        // real history with nobody the wiser.
        if let stillThere = try? threadRowExists(id), stillThere {
            XCTContext.runActivity(named: "codex integration cleanup leak") { activity in
                activity.add(XCTAttachment(string:
                    "thread/delete did not remove \(id) from ~/.codex/state_5.sqlite — needs manual cleanup"))
            }
        }
    }

    /// Polls `condition` until it is true or `timeout` elapses. Every wait in this file is
    /// bounded this way — a hanging integration test is worse than a missing one, and this
    /// suite runs in front of a human waiting at a terminal.
    private func waitUntil(
        timeout: TimeInterval, interval: TimeInterval = 0.1, _ condition: () throws -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if try condition() { return true }
            if Date() >= deadline { return false }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    /// `waitUntil` without the `async`, for the one synchronous test that needs a bound.
    private func waitSynchronously(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return condition()
    }

    private struct SandboxRun: CustomStringConvertible {
        let status: Int32
        let stdout: String
        let stderr: String
        var description: String { "exit \(status), stdout \(stdout.debugDescription), stderr \(stderr.debugDescription)" }
    }

    /// `codex sandbox <grant> -P <profile> -C <cwd> -- <command>`, bounded at 30 s. The grant is
    /// the RAW argv (`launchArguments`), never the shell-quoted `launchFlags`: `Process` does no
    /// shell parsing, so quotes left in would reach codex's TOML parser and break every value.
    private func runCodexSandbox(profile: String, grant: [String], cwd: URL,
                                 command: [String]) throws -> SandboxRun {
        let codex = Process()
        codex.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        codex.arguments = ["codex", "sandbox"] + grant + ["-P", profile, "-C", cwd.path, "--"] + command
        codex.currentDirectoryURL = cwd
        let out = Pipe()
        let err = Pipe()
        codex.standardOutput = out
        codex.standardError = err
        try codex.run()
        // A sandbox that hangs a connect must fail this test, not hang the human running it.
        let exited = waitSynchronously(timeout: 30) { !codex.isRunning }
        if !exited { codex.terminate(); codex.waitUntilExit() }
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return SandboxRun(status: exited ? codex.terminationStatus : -1,
                          stdout: stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                          stderr: stderr)
    }

    /// The opposite of `waitUntil`: polls `condition` for the whole `timeout` window and
    /// fails fast the instant it becomes true, rather than succeeding fast. A single check
    /// taken immediately after an action proves nothing about a claim like "not persisted,
    /// even seconds later" — something that persists on a short async delay would sail
    /// through a zero-delay check just as easily as something that never persists at all.
    private func staysFalse(
        for timeout: TimeInterval, interval: TimeInterval = 0.1, _ condition: () throws -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return false }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        return true
    }
}
