import IntakeKit
import XCTest
@testable import FlightDeck

@MainActor
final class SessionPersistenceTests: XCTestCase {
    final class CapturingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? {
            configs.append(config)
            return nil
        }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    /// In-memory stand-in for UserDefaults.
    final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        var saveCount = 0
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot; saveCount += 1 }
    }

    private let allDirsExist: (String) -> Bool = { _ in true }
    /// A lane's tab looks for its transcript before it starts, and must not look in the user's own.
    private let noTranscripts = FileManager.default.temporaryDirectory.appendingPathComponent("no-transcripts-\(UUID().uuidString)")

    /// v1 snapshots predate the field. Decoding must not throw, or the first launch after
    /// this change wipes every tab.
    func testV1SnapshotWithoutPinDecodes() throws {
        let id = UUID()
        let json = """
        {"sessions":[{"id":"\(id.uuidString)","title":"a","workingDirectory":"/w"}],\
        "sessionCounter":1}
        """
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))

        XCTAssertEqual(snapshot.sessions.first?.id, id)
        XCTAssertNil(snapshot.sessions.first?.pinnedConversationID)
    }

    func testRestoreDefaultsAnAbsentPinToTheTabID() {
        let id = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: id, title: "a", workingDirectory: "/w")],
            selectedSessionID: id,
            sessionCounter: 1
        )
        let store = SessionStore(provider: nil, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))
        XCTAssertEqual(store.repos.first?.sessions.first?.pinnedConversationID, id)
    }

    private final class Reporter: AgentLaunchFailureReporting {
        var errors: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { errors.append(error) }
    }

    /// Its agents edit and commit in whatever folder they start in. In the main checkout they would
    /// do a branch's work beside the agents of main.
    func testALaneTabNeverFallsBackToMain() async throws {
        let lane = LaneRef(branch: "fc/a-1a2b3c4d", worktree: "/w.fc/a-1a2b3c4d", index: 1)
        func entry(_ agent: AgentID, at directory: String) -> SessionSnapshot.Entry {
            .init(id: UUID(), title: "\(agent)", workingDirectory: "/w", transcriptDirectory: directory, activity: "busy",
                  agent: agent, swarmAgent: true, lane: lane)
        }
        // One agent had gone into a folder of the lane, and one into the main checkout itself.
        let entries = [entry(.claude, at: lane.worktree), entry(.claude, at: lane.worktree + "/sub"),
                       entry(.claude, at: "/w"), entry(.codex, at: lane.worktree)]
        let persistence = FakePersistence(), provider = CapturingProvider(), reporter = Reporter()
        persistence.stored = SessionSnapshot(sessions: entries, selectedSessionID: entries[0].id, sessionCounter: 4)
        let store = SessionStore(provider: provider, persistence: persistence)
        store.transcriptsRootOverride = noTranscripts
        store.launchFailureReporter = reporter
        var gone = true
        store.laneWorktreeExists = { _ in !gone }

        XCTAssertTrue(store.restore(directoryExists: { $0 == "/w" }))
        XCTAssertEqual(provider.configs.count, 0, "no terminal, so nothing runs anywhere")
        XCTAssertTrue(store.pendingPrompts.isEmpty, "nothing to continue")
        XCTAssertEqual(store.repos.flatMap(\.sessions).map(\.transcriptDirectory), entries.map(\.transcriptDirectory),
                       "the path is kept, for when the worktree is back")
        for entry in entries { XCTAssertEqual(store.notStarted[entry.id], "its worktree is gone") }
        XCTAssertEqual(reporter.errors.count, 1, "one alert for the branch, not one for each of its tabs")
        XCTAssertTrue(reporter.errors.first?.errorDescription?.contains("fc/a-1a2b3c4d") == true)

        XCTAssertEqual(store.respawnSurface(for: entries[0].id), .failed)
        XCTAssertEqual(provider.configs.count, 0)
        XCTAssertEqual(reporter.errors.count, 2, "Restart Terminal says why")

        store.closeSession(entries[0].id)
        XCTAssertNil(store.notStarted[entries[0].id])
        store.reopenLastClosed(directoryExists: { $0 == "/w" })
        XCTAssertEqual(provider.configs.count, 0, "a reopen either")
        XCTAssertEqual(reporter.errors.count, 2, "the branch's other tabs have said it")
        XCTAssertEqual(store.notStarted[entries[0].id], "its worktree is gone")

        let refused = await store.createSession(agent: .claude, in: "/w", selecting: false, swarmAgent: true, lane: lane)
        guard case .failure(let error) = refused else { return XCTFail("a new tab either") }
        XCTAssertTrue(error.errorDescription?.contains("its worktree is gone") == true, "\(error)")
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, entries.count)

        gone = false
        _ = store.respawnSurface(for: entries[0].id)
        XCTAssertEqual(provider.configs.map(\.workingDirectory), [lane.worktree])
        XCTAssertTrue(provider.configs.first?.initialInput?.contains("--resume") == true, "its conversation, not a new one")
        XCTAssertNil(store.notStarted[entries[0].id])
    }

    /// Its own worktree is the folder that is always right for it.
    func testALaneTabWhoseSubfolderIsGoneRestartsAtItsWorktree() {
        let lane = LaneRef(branch: "fc/a-1a2b3c4d", worktree: "/w.fc/a-1a2b3c4d", index: 1)
        let id = UUID(), persistence = FakePersistence(), provider = CapturingProvider()
        persistence.stored = SessionSnapshot(sessions: [.init(id: id, title: "a", workingDirectory: "/w",
                                                              transcriptDirectory: lane.worktree + "/sub", lane: lane)], sessionCounter: 1)
        let store = SessionStore(provider: provider, persistence: persistence)
        store.transcriptsRootOverride = noTranscripts
        let exists: (String) -> Bool = { $0 == "/w" || $0 == lane.worktree }
        XCTAssertTrue(store.restore(directoryExists: exists))
        XCTAssertEqual(provider.configs.map(\.workingDirectory), [lane.worktree])
        store.closeSession(id)
        store.reopenLastClosed(directoryExists: exists)
        XCTAssertEqual(store.session(for: id)?.transcriptDirectory, lane.worktree)
        XCTAssertNil(store.notStarted[id])
    }

    /// The project decides a lane's task store, so the tab stays with it.
    func testALaneTabStaysInItsProject() async throws {
        let store = SessionStore(provider: nil, persistence: FakePersistence())
        store.transcriptsRootOverride = noTranscripts
        store.laneWorktreeExists = { _ in true }
        let lane = LaneRef(branch: "fc/a-1a2b3c4d", worktree: "/w.fc/a-1a2b3c4d", index: 1)
        let id = try await store.createSession(agent: .claude, in: "/w", selecting: false, lane: lane).get()
        XCTAssertFalse(store.requestProjectMove(id, toProjectAt: "/other", directoryExists: { _ in true }).ok)
        store.newSession(in: URL(fileURLWithPath: "/other"))
        let pid = getpid()
        store.applyRegistry([pid: .init(pid: pid, sessionID: id, activity: .idle, waitingFor: nil, startedAt: 1, cwd: "/other",
                                        procStart: "now")])
        XCTAssertEqual(store.session(for: id)?.workingDirectory, "/w")

        // `/branch` in claude: the same process, another conversation.
        store.titleResolver = { _, _, done in done(nil) }
        let fork = UUID()
        store.applyRegistry([pid: .init(pid: pid, sessionID: fork, activity: .idle, waitingFor: nil, startedAt: 1,
                                        cwd: lane.worktree, procStart: "now")])
        XCTAssertEqual(store.session(for: id)?.pinnedConversationID, fork)
        XCTAssertEqual(store.session(for: id)?.lane, lane)
    }

    func testRestoreRoundTripsAPinnedConversation() {
        let id = UUID()
        let conversation = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: id, title: "a", workingDirectory: "/w", pinnedConversationID: conversation
            )],
            selectedSessionID: id,
            sessionCounter: 1
        )
        let store = SessionStore(provider: nil, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))
        XCTAssertEqual(store.repos.first?.sessions.first?.pinnedConversationID, conversation)
        XCTAssertEqual(persistence.stored?.sessions.first?.pinnedConversationID, conversation)
    }

    func testSnapshotRoundTripsThroughUserDefaults() {
        let suiteName = "test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsSessionPersistence(defaults: defaults)
        XCTAssertNil(store.load())

        let snap = SessionSnapshot(
            sessions: [.init(id: UUID(), title: "a", workingDirectory: "/w")],
            selectedSessionID: nil,
            sessionCounter: 3
        )
        store.save(snap)
        XCTAssertEqual(store.load(), snap)
    }

    func testCreatingASessionPersistsIt() {
        let fake = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        let session = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))

        XCTAssertEqual(fake.stored?.sessions.map(\.id), [session.id])
        XCTAssertEqual(fake.stored?.selectedSessionID, session.id)
    }

    func testRenamePersistsTheNewTitle() {
        let fake = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        let session = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        store.rename(session.id, to: "renamed")
        XCTAssertEqual(fake.stored?.sessions.first?.title, "renamed")
    }

    func testClosePersistsRemoval() {
        let fake = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        let session = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        store.closeSession(session.id)
        XCTAssertEqual(fake.stored?.sessions.count, 0)
    }

    func testRestoreRebuildsReposGroupedAndOrdered() {
        let fake = FakePersistence()
        let a = UUID(), b = UUID(), c = UUID()
        fake.stored = SessionSnapshot(
            sessions: [
                .init(id: a, title: "one", workingDirectory: "/work/foo"),
                .init(id: b, title: "two", workingDirectory: "/work/bar"),
                .init(id: c, title: "three", workingDirectory: "/work/foo"),
            ],
            selectedSessionID: b,
            sessionCounter: 3
        )

        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        XCTAssertTrue(store.restore(directoryExists: allDirsExist))

        XCTAssertEqual(store.repos.map(\.displayName), ["foo", "bar"])
        XCTAssertEqual(store.repos[0].sessions.map(\.title), ["one", "three"])
        XCTAssertEqual(store.repos[1].sessions.map(\.title), ["two"])
        XCTAssertEqual(store.selectedSessionID, b)
    }

    func testRestoreResumesEachClaudeConversation() {
        let provider = CapturingProvider()
        let fake = FakePersistence()
        let a = UUID()
        fake.stored = SessionSnapshot(
            sessions: [.init(id: a, title: "one", workingDirectory: "/work/foo")],
            selectedSessionID: a,
            sessionCounter: 1
        )

        let store = SessionStore(provider: provider, persistence: fake)
        XCTAssertTrue(store.restore(directoryExists: allDirsExist))
        XCTAssertEqual(
            provider.configs.first?.initialInput,
            ClaudeSession.resumeCommand(sessionID: a)
        )
    }

    func testRestoreDropsSessionsWhoseDirectoryIsGone() {
        let fake = FakePersistence()
        fake.stored = SessionSnapshot(
            sessions: [
                .init(id: UUID(), title: "gone", workingDirectory: "/work/deleted"),
                .init(id: UUID(), title: "kept", workingDirectory: "/work/foo"),
            ],
            selectedSessionID: nil,
            sessionCounter: 2
        )

        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        XCTAssertTrue(store.restore(directoryExists: { $0 != "/work/deleted" }))
        XCTAssertEqual(store.repos.flatMap(\.sessions).map(\.title), ["kept"])
    }

    /// The counter must survive so a new session cannot collide with a restored name.
    func testRestoredCounterAvoidsTitleCollision() {
        let fake = FakePersistence()
        fake.stored = SessionSnapshot(
            sessions: [.init(id: UUID(), title: "session 3", workingDirectory: "/work/foo")],
            selectedSessionID: nil,
            sessionCounter: 3
        )

        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        XCTAssertTrue(store.restore(directoryExists: allDirsExist))
        let fresh = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        XCTAssertEqual(fresh.title, "session 4")
    }

    /// When the persisted selection's directory is gone, the fallback must be the FIRST
    /// surviving session in restored order — not an arbitrary one. A `Set` here would
    /// make this nondeterministic.
    func testRestoreSelectsFirstSurvivingSessionWhenSelectionIsDropped() {
        let fake = FakePersistence()
        let gone = UUID(), first = UUID(), second = UUID()
        fake.stored = SessionSnapshot(
            sessions: [
                .init(id: gone, title: "gone", workingDirectory: "/work/deleted"),
                .init(id: first, title: "first", workingDirectory: "/work/foo"),
                .init(id: second, title: "second", workingDirectory: "/work/bar"),
            ],
            selectedSessionID: gone,
            sessionCounter: 3
        )

        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        XCTAssertTrue(store.restore(directoryExists: { $0 != "/work/deleted" }))
        XCTAssertEqual(store.selectedSessionID, first)
    }

    func testRestoreReturnsFalseWhenNothingStored() {
        let store = SessionStore(provider: CapturingProvider(), persistence: FakePersistence())
        XCTAssertFalse(store.restore(directoryExists: allDirsExist))
        XCTAssertTrue(store.repos.isEmpty)
    }

    /// A repeat call must not duplicate sessions. There is no production path that makes
    /// one, but `restore()` stays internal (not `private`) for testability, so nothing
    /// stops a second call from happening; the `repos.isEmpty` guard is what makes that safe.
    func testRestoreIsIdempotent() {
        let fake = FakePersistence()
        fake.stored = SessionSnapshot(
            sessions: [.init(id: UUID(), title: "one", workingDirectory: "/work/foo")],
            selectedSessionID: nil,
            sessionCounter: 1
        )

        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        XCTAssertTrue(store.restore(directoryExists: allDirsExist))
        XCTAssertFalse(store.restore(directoryExists: allDirsExist), "second call must be a no-op")
        XCTAssertEqual(store.repos.flatMap(\.sessions).map(\.title), ["one"])
    }

    /// `resetState` is only reachable via the production `init(ghostty:resetState:)` path,
    /// so this drives that initializer — but with an injected temp-directory store. Using the
    /// default would write a seeded snapshot over the developer's real
    /// `~/Library/Application Support/Flight Deck/sessions.json`.
    func testResetStateSkipsRestoreEvenWithAStoredSnapshot() throws {
        let dir = try makeTempDir()
        let persistence = FileSessionPersistence(directory: dir, legacyDefaults: nil)
        persistence.save(SessionSnapshot(
            sessions: [.init(id: UUID(), title: "stale", workingDirectory: "/work/foo")],
            selectedSessionID: nil,
            sessionCounter: 1
        ))

        let store = SessionStore(ghostty: nil, resetState: true, persistence: persistence)

        XCTAssertFalse(store.repos.flatMap(\.sessions).map(\.title).contains("stale"))
    }

    /// Pumps the run loop long enough for the shared `WatchClock` to beat at least once,
    /// plus room for the read it schedules off the main actor to come back.
    ///
    /// Requires the store under test to report itself as frontmost (`appIsActive = { true }`):
    /// the clock polls every 500 ms in the foreground but backs off to 2 s when the app is
    /// inactive, and a headless `xctest` run is always inactive. See `WatchClock`.
    private func waitForWatcher() {
        let exp = expectation(description: "watcher tick")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { exp.fulfill() }
        wait(for: [exp], timeout: 3.0)
    }

    /// End-to-end regression for the restore bug: reaches the watcher only through the
    /// store (as production does), so the store↔watcher↔`applyExternalTitle` wiring is
    /// actually exercised. `SessionStore.transcriptsRootOverride` exists precisely for this.
    ///
    /// Restores a session whose transcript already contains a `custom-title` line with a
    /// *different* title (as if a rename had happened in a prior run, or the file were
    /// just large) and confirms the first drain does not clobber the restored title with
    /// it. Then appends a genuinely new `custom-title` line and confirms that one IS
    /// applied, proving tailing still works after the seek-to-end seed.
    func testRestoredWatcherDoesNotReplayStaleTitleButStillTailsNewOnes() throws {
        let sid = UUID()
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swsync-workdir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let projectsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("swsync-projects-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: projectsRoot) }

        let transcriptURL = ClaudeSession.transcriptURL(
            sessionID: sid, workingDirectory: workDir.path, projectsRoot: projectsRoot
        )
        try FileManager.default.createDirectory(
            at: transcriptURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        func customTitleLine(_ title: String) -> String {
            #"{"type":"custom-title","customTitle":"\#(title)","sessionId":"\#(sid.uuidString.lowercased())"}"#
                + "\n"
        }

        // The transcript already contains a stale rename, as if it were a large
        // pre-existing conversation from a previous run.
        try customTitleLine("stale title").data(using: .utf8)!.write(to: transcriptURL)

        let fake = FakePersistence()
        fake.stored = SessionSnapshot(
            sessions: [.init(id: sid, title: "restored title", workingDirectory: workDir.path)],
            selectedSessionID: sid,
            sessionCounter: 1
        )

        let store = SessionStore(provider: CapturingProvider(), persistence: fake)
        store.transcriptsRootOverride = projectsRoot
        // Poll at the foreground cadence: this test asserts on watcher ticks in real time,
        // and a headless run is never frontmost. See `waitForWatcher`.
        store.appIsActive = { true }
        XCTAssertTrue(store.restore(directoryExists: allDirsExist))
        XCTAssertEqual(store.title(of: sid), "restored title")

        waitForWatcher()
        XCTAssertEqual(
            store.title(of: sid), "restored title",
            "the stale on-disk title must not clobber the restored one"
        )

        try (customTitleLine("stale title") + customTitleLine("fresh title"))
            .data(using: .utf8)!.write(to: transcriptURL)

        waitForWatcher()
        XCTAssertEqual(store.title(of: sid), "fresh title")
    }

    // MARK: Recorded activity and unread

    /// Snapshots predating these fields must still decode, or the first launch after this
    /// change wipes every tab — the same rule `testV1SnapshotWithoutPinDecodes` pins.
    func testSnapshotWithoutActivityOrUnreadDecodes() throws {
        let id = UUID()
        let json = """
        {"sessions":[{"id":"\(id.uuidString)","title":"a","workingDirectory":"/w"}],\
        "sessionCounter":1}
        """
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))

        XCTAssertEqual(snapshot.sessions.first?.id, id)
        XCTAssertNil(snapshot.sessions.first?.activity)
        XCTAssertNil(snapshot.sessions.first?.unread)
    }

    func testPersistRecordsEachSessionsActivity() {
        let persistence = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)
        let a = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        let b = store.newSession(in: URL(fileURLWithPath: "/work/bar", isDirectory: true))

        store.applyRegistryForTesting([
            a.id: SessionStatus(activity: .busy),
            b.id: SessionStatus(activity: .waiting),
        ])
        // `applyRegistryForTesting` routes through `commitStatuses`, which already calls
        // `persist()` itself on a real transition — the line below is not forcing a save,
        // it is redundant with the one `commitStatuses` just did.
        store.selectedSessionID = a.id

        let stored = persistence.stored?.sessions ?? []
        XCTAssertEqual(stored.first(where: { $0.id == a.id })?.activity, "busy")
        XCTAssertEqual(stored.first(where: { $0.id == b.id })?.activity, "waiting")
    }

    /// A tab with no `claude` registered records no activity. Absent is not the same as
    /// idle, and restore has to be able to tell them apart.
    func testPersistRecordsNoActivityForASessionWithNoStatus() {
        let persistence = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)
        let a = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))

        XCTAssertNil(persistence.stored?.sessions.first(where: { $0.id == a.id })?.activity)
    }

    // MARK: Restoring unread marks

    func testRestoreSeedsUnreadMarks() {
        let unread = UUID()
        let read = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: unread, title: "a", workingDirectory: "/w", unread: true),
                .init(id: read, title: "b", workingDirectory: "/w"),
            ],
            // Recorded explicitly, and on the READ session. With no recorded selection,
            // restore falls back to `restoredIDs.first` — which is `unread`, since both
            // fixtures share a working directory and land in one repo in encounter order —
            // and the selection's `didSet` would clear the very mark this test asserts. The
            // fallback is correct behaviour; the fixture simply must not aim it at the
            // session under test.
            selectedSessionID: read,
            sessionCounter: 2
        )
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))

        XCTAssertTrue(store.unreadIdle.contains(unread))
        XCTAssertFalse(store.unreadIdle.contains(read))
    }

    /// The tab you land on is in front of you, so it comes back read. Seeding happens before
    /// the selection is assigned, whose `didSet` clears the mark — and `observeAppActivation`
    /// would clear it a moment later at launch regardless.
    func testTheRestoredSelectionComesBackRead() {
        let selected = UUID()
        let other = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: selected, title: "a", workingDirectory: "/w", unread: true),
                // A second unread session, unselected, so the test can tell "the seeding
                // line runs at all" apart from "the selection clears its own mark" — with
                // the seeding line deleted this one would come back unmarked too.
                .init(id: other, title: "b", workingDirectory: "/w", unread: true),
            ],
            selectedSessionID: selected,
            sessionCounter: 2
        )
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))

        XCTAssertFalse(store.unreadIdle.contains(selected))
        XCTAssertTrue(store.unreadIdle.contains(other), "an unselected session's mark must restore")
    }

    /// A mark for a session whose directory has gone is not restored, because the session
    /// itself is not — there would be no row to draw it on.
    func testAMarkForADroppedSessionIsNotRestored() {
        let gone = UUID()
        let kept = UUID()
        let elsewhere = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                // Recorded selected and read, and restored, so the fallback in `restore()`
                // does not land on `kept` and clear its mark via `selectedSessionID`'s
                // `didSet` — the same trap `testRestoreSeedsUnreadMarks` guards against.
                .init(id: elsewhere, title: "a", workingDirectory: "/elsewhere"),
                .init(id: gone, title: "b", workingDirectory: "/gone", unread: true),
                // A second unread session whose directory does exist, so the test can tell
                // "the drop actually happened" apart from "nothing was ever seeded" — with
                // the seeding line deleted this one would come back unmarked too.
                .init(id: kept, title: "c", workingDirectory: "/kept", unread: true),
            ],
            selectedSessionID: elsewhere,
            sessionCounter: 3
        )
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)

        store.restore(directoryExists: { $0 == "/kept" || $0 == "/elsewhere" })

        XCTAssertFalse(store.unreadIdle.contains(gone))
        XCTAssertTrue(store.unreadIdle.contains(kept), "a restored session's mark must restore")
    }

    /// Case (c) — a snapshot that recorded no selection at all. Untested until a Task 6
    /// regression walked straight through the gap: restore must still come up with a session
    /// selected, not with tabs in the sidebar and the "No Session" empty state beside them.
    func testRestoreSelectsTheFirstSessionWhenNoSelectionWasRecorded() {
        let first = UUID()
        let second = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: first, title: "a", workingDirectory: "/w"),
                .init(id: second, title: "b", workingDirectory: "/w"),
            ],
            selectedSessionID: nil,
            sessionCounter: 2
        )
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))

        XCTAssertEqual(store.selectedSessionID, first)
    }

    /// The write side of the round trip. Task 2's tests covered `activity`; this covers
    /// `unread`, which is deliberately written as `true`-or-absent rather than `true`/`false`
    /// so the JSON stays readable.
    func testPersistRecordsUnreadAsTrueOrAbsent() {
        let persistence = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)
        let marked = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        let clean = store.newSession(in: URL(fileURLWithPath: "/work/bar", isDirectory: true))

        store.markUnreadForTesting([marked.id])
        // `markUnreadForTesting` mutates the set without saving; a selection write persists.
        store.selectedSessionID = clean.id

        let stored = persistence.stored?.sessions ?? []
        XCTAssertEqual(stored.first(where: { $0.id == marked.id })?.unread, true)
        XCTAssertNil(stored.first(where: { $0.id == clean.id })?.unread)
    }

    /// The write side of the round trip for `hasBackgroundWork`, mirroring
    /// `testPersistRecordsUnreadAsTrueOrAbsent` just above. Every migration/restore test
    /// covering this field (`BackgroundWorkLatchTests`, `SessionAutoResumeTests`) hand-builds
    /// a `SessionSnapshot.Entry` directly rather than driving `persist()` itself, so without
    /// this the write in `SessionStore.swift` —
    /// `hasBackgroundWork: backgroundWorkSessions.contains($0.id) ? true : nil` — could be
    /// deleted or inverted and every other test would stay green.
    func testPersistRecordsHasBackgroundWorkAsTrueOrAbsent() {
        let persistence = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)
        let marked = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        let clean = store.newSession(in: URL(fileURLWithPath: "/work/bar", isDirectory: true))

        store.applyRegistry([1: .init(
            pid: 1, sessionID: marked.pinnedConversationID, activity: .idle, waitingFor: nil,
            startedAt: 1, cwd: "/work/foo", procStart: "start-a", reportsBackgroundWork: true
        )])

        let stored = persistence.stored?.sessions ?? []
        XCTAssertEqual(stored.first(where: { $0.id == marked.id })?.hasBackgroundWork, true)
        XCTAssertNil(stored.first(where: { $0.id == clean.id })?.hasBackgroundWork)
    }

    /// The production entry point, not the `markUnreadForTesting` seam above: `markUnread`
    /// persists immediately (see its doc comment), and the write must survive a genuine
    /// restore into a fresh store — the way `testRestoreSeedsUnreadMarks` drives a mark that
    /// arrived some other way.
    func testMarkUnreadPersistsAndSurvivesRestore() {
        let persistence = FakePersistence()
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence)
        let marked = store.newSession(in: URL(fileURLWithPath: "/work/foo", isDirectory: true))
        // Created after `marked`, so it — not `marked` — holds the selection below, keeping
        // `marked`'s mark from being cleared by `selectedSessionID`'s own `didSet`.
        let other = store.newSession(in: URL(fileURLWithPath: "/work/bar", isDirectory: true))

        store.markUnread(marked.id)

        XCTAssertEqual(
            persistence.stored?.sessions.first(where: { $0.id == marked.id })?.unread, true,
            "markUnread must persist immediately"
        )

        let restored = SessionStore(provider: CapturingProvider(), persistence: persistence)
        XCTAssertTrue(restored.restore(directoryExists: allDirsExist))
        XCTAssertTrue(restored.unreadIdle.contains(marked.id))
        XCTAssertFalse(restored.unreadIdle.contains(other.id))
    }

    // MARK: Restoring a session that was in a worktree

    /// Snapshots predating the project/transcript split carry no `transcriptDirectory`, and
    /// must still decode — the same wipe-every-tab rule `testV1SnapshotWithoutPinDecodes`
    /// pins.
    func testSnapshotWithoutTranscriptDirectoryDecodes() throws {
        let id = UUID()
        let json = """
        {"sessions":[{"id":"\(id.uuidString)","title":"a","workingDirectory":"/w"}],\
        "sessionCounter":1}
        """
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))

        XCTAssertEqual(snapshot.sessions.first?.id, id)
        XCTAssertNil(snapshot.sessions.first?.transcriptDirectory)
    }

    /// A tab that was inside a git worktree comes back filed under its project but pointed at
    /// the directory `claude` was actually working in — both the watcher and the terminal.
    /// The terminal is the sharper of the two: `ClaudeSession.resumeCommand` runs
    /// `claude --resume <id>` in the shell's cwd, and from the project root it finds no
    /// conversation, falls through to its `|| claude --session-id <id>` branch and comes back
    /// with the history silently gone.
    func testRestoreFilesAWorktreeSessionUnderItsProjectAndFollowsTheWorktree() {
        let id = UUID()
        let worktree = "/w/.claude/worktrees/x"
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: id, title: "a", workingDirectory: "/w", transcriptDirectory: worktree
            )],
            selectedSessionID: id,
            sessionCounter: 1
        )
        let provider = CapturingProvider()
        let store = SessionStore(provider: provider, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))

        XCTAssertEqual(store.repos.map(\.url.path), ["/w"])
        XCTAssertEqual(store.repos.first?.sessions.map(\.id), [id])
        XCTAssertEqual(provider.configs.last?.workingDirectory, worktree)
        XCTAssertEqual(
            store.watchedTranscriptURL(of: id),
            ClaudeSession.transcriptURL(
                sessionID: id, workingDirectory: worktree, projectsRoot: store.transcriptsRoot(forAccount: nil)
            )
        )
        XCTAssertEqual(persistence.stored?.sessions.first?.transcriptDirectory, worktree)
    }

    /// The worktree has been deleted since the last run — the usual end of one. Starting the
    /// shell in a directory that is not there gets a terminal that cannot run anything, so
    /// the project directory is the fallback. The session is not dropped: its *project* is
    /// still there, and that is what `restore` gates on.
    ///
    /// The watcher has to fall back with it. `claude` is now started in the project and
    /// writes its transcript there, so a tab left watching the dead worktree's transcript
    /// would show no titles and no sub-agent counts until some later registry tick happened
    /// to retarget it — and would persist the dead path back out in the meantime.
    func testRestoreFallsBackToTheProjectWhenTheWorktreeIsGone() {
        let id = UUID()
        let worktree = "/w/.claude/worktrees/gone"
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: id, title: "a", workingDirectory: "/w", transcriptDirectory: worktree
            )],
            selectedSessionID: id,
            sessionCounter: 1
        )
        let provider = CapturingProvider()
        let store = SessionStore(provider: provider, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))

        XCTAssertEqual(store.repos.first?.sessions.map(\.id), [id])
        XCTAssertEqual(provider.configs.last?.workingDirectory, "/w")
        XCTAssertEqual(
            store.watchedTranscriptURL(of: id),
            ClaudeSession.transcriptURL(
                sessionID: id, workingDirectory: "/w", projectsRoot: store.transcriptsRoot(forAccount: nil)
            )
        )
        XCTAssertEqual(persistence.stored?.sessions.first?.transcriptDirectory, "/w")
    }

    /// A pre-split snapshot has one directory and it means both things, so restoring it must
    /// behave exactly as it did before the split — terminal and transcript alike at the
    /// project. Absent is read as "same as `workingDirectory`", never as empty.
    func testRestoreOfAPreSplitEntryUsesTheProjectForBoth() {
        let id = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: id, title: "a", workingDirectory: "/w")],
            selectedSessionID: id,
            sessionCounter: 1
        )
        let provider = CapturingProvider()
        let store = SessionStore(provider: provider, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: allDirsExist))

        XCTAssertEqual(provider.configs.last?.workingDirectory, "/w")
        XCTAssertEqual(
            store.watchedTranscriptURL(of: id),
            ClaudeSession.transcriptURL(
                sessionID: id, workingDirectory: "/w", projectsRoot: store.transcriptsRoot(forAccount: nil)
            )
        )
        XCTAssertEqual(persistence.stored?.sessions.first?.transcriptDirectory, "/w")
    }

    // MARK: - FileSessionPersistence

    /// Each test gets its own directory so they never touch the real
    /// ~/Library/Application Support/Flight Deck, and never each other.
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("FlightDeckPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// A defaults domain scoped to one test, so migration tests cannot read or clobber the
    /// real `dev.flightdeck.FlightDeck` domain.
    private func makeScratchDefaults() -> UserDefaults {
        let name = "dev.flightdeck.FlightDeckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return defaults
    }

    private func makeSnapshot(title: String = "a") -> SessionSnapshot {
        let id = UUID()
        return SessionSnapshot(
            sessions: [.init(id: id, title: title, workingDirectory: "/w")],
            selectedSessionID: id,
            sessionCounter: 1
        )
    }

    func testFileStoreRoundTripsThroughDisk() throws {
        let dir = try makeTempDir()
        let snapshot = makeSnapshot()

        FileSessionPersistence(directory: dir, legacyDefaults: nil).save(snapshot)

        // A *separate* instance, so this reads the file rather than any in-memory state.
        let reloaded = FileSessionPersistence(directory: dir, legacyDefaults: nil).load()
        XCTAssertEqual(reloaded, snapshot)
    }

    func testFileStoreReturnsNilWhenNothingIsStored() throws {
        let dir = try makeTempDir()
        XCTAssertNil(FileSessionPersistence(directory: dir, legacyDefaults: nil).load())
    }

    func testFileStoreCreatesItsDirectory() throws {
        // The real Application Support subdirectory does not exist on a fresh install.
        let dir = try makeTempDir().appendingPathComponent("not/created/yet", isDirectory: true)
        let snapshot = makeSnapshot()

        FileSessionPersistence(directory: dir, legacyDefaults: nil).save(snapshot)

        XCTAssertEqual(FileSessionPersistence(directory: dir, legacyDefaults: nil).load(), snapshot)
    }

    func testMigratesFromDefaultsOnFirstLoadAndClearsTheOldKey() throws {
        let dir = try makeTempDir()
        let defaults = makeScratchDefaults()
        let snapshot = makeSnapshot(title: "carried over")
        defaults.set(try JSONEncoder().encode(snapshot), forKey: FileSessionPersistence.legacyKey)

        let migrated = FileSessionPersistence(directory: dir, legacyDefaults: defaults).load()

        XCTAssertEqual(migrated, snapshot, "the upgrade must not drop the user's tabs")
        XCTAssertNil(
            defaults.data(forKey: FileSessionPersistence.legacyKey),
            "the old key must be cleared so there is one source of truth"
        )
        // And it is now genuinely on disk, not just returned once.
        XCTAssertEqual(FileSessionPersistence(directory: dir, legacyDefaults: nil).load(), snapshot)
    }

    func testFileWinsOverLegacyDefaults() throws {
        let dir = try makeTempDir()
        let defaults = makeScratchDefaults()
        let stale = makeSnapshot(title: "stale defaults copy")
        defaults.set(try JSONEncoder().encode(stale), forKey: FileSessionPersistence.legacyKey)
        let current = makeSnapshot(title: "current file copy")
        FileSessionPersistence(directory: dir, legacyDefaults: nil).save(current)

        let loaded = FileSessionPersistence(directory: dir, legacyDefaults: defaults).load()

        XCTAssertEqual(loaded, current, "a leftover defaults blob must never resurrect old state")
    }

    func testMigrationIsANoOpWhenNothingWasStored() throws {
        let dir = try makeTempDir()
        let defaults = makeScratchDefaults()
        XCTAssertNil(FileSessionPersistence(directory: dir, legacyDefaults: defaults).load())
    }

    /// Snapshots predating the field must still decode, or the first launch after this
    /// change wipes every tab.
    func testSnapshotWithoutTerminalSizeDecodes() throws {
        let id = UUID()
        let json = """
        {"sessions":[{"id":"\(id.uuidString)","title":"a","workingDirectory":"/w"}],\
        "sessionCounter":1}
        """
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))

        XCTAssertEqual(snapshot.sessions.first?.id, id)
        XCTAssertNil(snapshot.terminalSize)
    }

    func testTerminalSizeRoundTrips() throws {
        var snapshot = SessionSnapshot(sessions: [], sessionCounter: 0)
        snapshot.terminalSize = .init(width: 742.5, height: 618)

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: data)

        XCTAssertEqual(decoded.terminalSize, .init(width: 742.5, height: 618))
    }

    func testASwarmTabSurvivesTheRoundTripAndAnOlderSnapshotHasNone() throws {
        let entry = SessionSnapshot.Entry(id: UUID(), title: "t", workingDirectory: "/tmp/p", swarmAgent: true)
        XCTAssertEqual(try JSONDecoder().decode(SessionSnapshot.Entry.self, from: JSONEncoder().encode(entry)).swarmAgent, true)
        let older = Data(#"{"id":"\#(UUID().uuidString)","title":"t","workingDirectory":"/tmp/p"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(SessionSnapshot.Entry.self, from: older).swarmAgent)
    }

    /// The migration that needs no migration: an absent key is nil is the built-in home.
    func testASnapshotWithoutAnAccountDecodesAsNil() throws {
        let json = Data(#"{"sessions":[{"id":"00000000-0000-0000-0000-000000000001","title":"s","workingDirectory":"/p"}],"sessionCounter":1}"#.utf8)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: json)
        XCTAssertNil(snapshot.sessions[0].accountID)
    }

    func testAnAccountSurvivesTheRoundTrip() throws {
        let id = UUID()
        let entry = SessionSnapshot.Entry(
            id: UUID(), title: "s", workingDirectory: "/p", accountID: id
        )
        var snapshot = SessionSnapshot()
        snapshot.sessions = [entry]
        let decoded = try JSONDecoder().decode(
            SessionSnapshot.self, from: try JSONEncoder().encode(snapshot)
        )
        XCTAssertEqual(decoded.sessions[0].accountID, id)
    }

}
