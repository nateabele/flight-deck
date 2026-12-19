// Tests/FlightDeckTests/TeleportLaunchTests.swift
import XCTest
import FleetKit
@testable import FlightDeck

/// `SessionStore.openTeleport` and the restore rule for teleported tabs. No `git`, no `claude`:
/// the worktree seam returns a path, the provider never spawns a surface, and the transcript
/// check is a closure.
@MainActor
final class TeleportLaunchTests: XCTestCase {
    final class CapturingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? {
            configs.append(config)
            return nil
        }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    final class SpyReporter: AgentLaunchFailureReporting {
        var errors: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { errors.append(error) }
    }

    /// Records links and answers `cloudSessions` from `sessions`; everything else is inert.
    private final class LinkRecordingIndex: SearchIndex {
        var links: [CloudLink] = []
        var sessions: [StoredCloudSession] = []
        var onRecord: () -> Void = {}

        func recordCloudLink(_ link: CloudLink) throws {
            onRecord()
            links.append(link)
        }
        func ingest(_: [IndexedMessage], for: TranscriptRef, offset: UInt64?) throws {}
        func readOffset(for: URL) -> UInt64 { 0 }
        func search(_: String, projects: [String], limit: Int) throws -> [TranscriptHit] { [] }
        func conversationNames() throws -> [String: IndexedConversation] { [:] }
        func setConversationName(_: String, projectPath: String, agent: String, for: String) throws {}
        func prune(keepingSources: Set<URL>, projects: Set<String>) throws {}
        func messageCount(forConversation: String) throws -> Int { 0 }
        func transcriptLocation(
            forConversation: String
        ) throws -> (workingDirectory: String, transcriptPath: String, agent: String)? { nil }
        func upsertCloudSessions(_: [CloudSessionSummary], account: String, listedAt: Date) throws {}
        func finishCloudListing(account: String, listed: Set<CloudSessionID>) throws {}
        func retainCloudOwners(_ accounts: Set<String>) throws {}
        func ingestCloudMessages(
            _: [CloudIndexedMessage], for: CloudSessionID, lastSequence: Int, textAsOf: Date
        ) throws {}
        func cloudSessions() throws -> [StoredCloudSession] { sessions }
        func cloudLink(forLocalConversation id: UUID) throws -> CloudLink? {
            links.last { $0.localConversationID == id }
        }
        func setCloudProjectPath(_: String?, for: CloudSessionID) throws {}
    }

    private final class LiveDaemons: DaemonControlling {
        func isLive(_ id: UUID) -> Bool { true }
        func isLive(socketPath: String) -> Bool { true }
        func daemonPID(_ id: UUID) -> pid_t? { nil }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }

    /// Written from the worktree seam, which runs off the main actor.
    private final class Flag: @unchecked Sendable { var value: Bool? }

    /// Every call the worktree seam received. Written off the main actor.
    private final class PrepareLog: @unchecked Sendable {
        struct Call { let checkout: String; let plan: TeleportPlan; let preferred: String? }
        private let lock = NSLock()
        private var _calls: [Call] = []
        var calls: [Call] { lock.withLock { _calls } }
        func record(_ checkout: String, _ plan: TeleportPlan, _ preferred: String?) {
            lock.withLock { _calls.append(Call(checkout: checkout, plan: plan, preferred: preferred)) }
        }
    }

    private let checkout = "/w/widget"
    private let worktree = "/w/widget/.claude/worktrees/teleport-encrypt1"
    private let cloudID = CloudSessionID(rawValue: "session_01FieldLevelEncrypt1")
    private let title = "Field-level encryption options"

    private func plan(account: String = SessionStore.builtInClaudeAccountID) -> TeleportPlan {
        TeleportPlan(
            cloudID: cloudID, accountID: account, title: title, repo: "acme/widget",
            branch: "claude/encryption", checkout: checkout
        )
    }

    private func account(_ name: String) -> AgentAccount {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("TeleportLaunchTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return AgentAccount(agent: .claude, displayName: name, home: home)
    }

    private func makeStore(
        preferences: PreferencesStore? = nil, persistence: SessionPersisting? = nil,
        provider: CapturingProvider = CapturingProvider(), index: LinkRecordingIndex = LinkRecordingIndex(),
        reporter: SpyReporter? = nil
    ) -> SessionStore {
        let store = SessionStore(provider: provider, persistence: persistence, preferences: preferences)
        store.titleResolver = { _, _, done in done(nil) }
        store.searchIndex = index
        store.launchFailureReporter = reporter ?? SpyReporter()
        let worktree = worktree
        store.prepareTeleportWorktree = { _, _, _ in worktree }
        // The fixture's paths are not on disk; a test about a lost worktree says so itself.
        store.teleportWorktreeExists = { _ in true }
        return store
    }

    private func teleportPrefix(_ localID: UUID) -> String {
        "claude --teleport \(cloudID.rawValue) --session-id \(localID.uuidString.lowercased())"
    }

    // MARK: - Account

    /// The project is assigned to one login, the session belongs to another: the tab runs as the
    /// session's owner, since only that login can fetch the session.
    func testTeleportUsesOwningAccountNotResolver() async throws {
        let assigned = account("assigned")
        let owner = account("owner")
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [assigned, owner]
        preferences.preferences.storedProjectSettings = [
            checkout: ProjectSettings(accounts: [.claude: .account(assigned.id)])
        ]
        let store = makeStore(preferences: preferences)

        let result = await store.openTeleport(plan(account: owner.id.uuidString), checkout: checkout, selecting: true)

        let id = try result.get()
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.accountID, owner.id)
    }

    func testBuiltInAccountIDResolvesBuiltInHome() async throws {
        let assigned = account("assigned")
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [assigned]
        preferences.preferences.storedProjectSettings = [
            checkout: ProjectSettings(accounts: [.claude: .account(assigned.id)])
        ]
        let store = makeStore(preferences: preferences)

        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        let session = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertNil(session.accountID, "nil is the built-in home")
    }

    func testUnknownAccountOpensNothing() async {
        let index = LinkRecordingIndex()
        let provider = CapturingProvider()
        let store = makeStore(provider: provider, index: index)
        let prepared = Flag()
        store.prepareTeleportWorktree = { _, _, _ in prepared.value = true; return "/nowhere" }

        let result = await store.openTeleport(plan(account: UUID().uuidString), checkout: checkout, selecting: true)

        XCTAssertEqual(result, .failure(.accountUnavailable))
        XCTAssertNil(prepared.value, "no worktree for a session nobody here can fetch")
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty)
        XCTAssertTrue(index.links.isEmpty)
        XCTAssertTrue(provider.configs.isEmpty)
    }

    // MARK: - Launch

    func testLinkRecordedBeforeLaunch() async throws {
        let index = LinkRecordingIndex()
        let provider = CapturingProvider()
        let store = makeStore(provider: provider, index: index)
        var tabsAtRecord = -1, surfacesAtRecord = -1
        index.onRecord = {
            tabsAtRecord = store.repos.flatMap(\.sessions).count
            surfacesAtRecord = provider.configs.count
        }

        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        XCTAssertEqual(tabsAtRecord, 0)
        XCTAssertEqual(surfacesAtRecord, 0)
        let link = try XCTUnwrap(index.links.first)
        let session = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(link.cloudID, cloudID)
        XCTAssertEqual(link.localConversationID, session.pinnedConversationID)
        XCTAssertEqual(link.accountID, SessionStore.builtInClaudeAccountID)
        XCTAssertEqual(link.checkoutPath, checkout)
        XCTAssertEqual(link.worktreePath, worktree)
    }

    func testInitialInputIsTeleportWithPinnedID() async throws {
        let provider = CapturingProvider()
        let store = makeStore(provider: provider)

        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        let session = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertNotEqual(session.pinnedConversationID, session.id, "a minted local id, not the tab id")
        XCTAssertEqual(session.cloudSessionID, cloudID)
        XCTAssertEqual(session.title, title)
        XCTAssertEqual(session.workingDirectory, checkout, "filed under the checkout's project")
        XCTAssertEqual(session.transcriptDirectory, worktree, "claude runs in the worktree")
        XCTAssertEqual(store.repos.map(\.url.path), [checkout])
        XCTAssertEqual(store.selectedSessionID, id)
        let config = try XCTUnwrap(provider.configs.last)
        XCTAssertEqual(config.workingDirectory, worktree)
        let input = try XCTUnwrap(config.initialInput)
        XCTAssertTrue(input.hasPrefix(teleportPrefix(session.pinnedConversationID)), input)
        XCTAssertTrue(input.hasSuffix("\n"))
        XCTAssertFalse(input.contains("--resume"))
    }

    func testRenameQueuedAfterLaunch() async throws {
        let store = makeStore()
        let onScreen = store.newSession(in: URL(fileURLWithPath: "/w/other", isDirectory: true))

        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: false).get()

        XCTAssertEqual(store.pendingPrompts[id]?.text, "/rename Field-level encryption options")
        XCTAssertEqual(store.selectedSessionID, onScreen.id, "a client's teleport leaves the desk's selection alone")
    }

    func testWorktreeFailureOpensNothing() async {
        let index = LinkRecordingIndex()
        let provider = CapturingProvider()
        let store = makeStore(provider: provider, index: index)
        store.prepareTeleportWorktree = { _, _, _ in throw TeleportWorktreeError.noMatchingRemote("acme/widget") }

        let result = await store.openTeleport(plan(), checkout: checkout, selecting: true)

        guard case .failure(.worktree(let message)) = result else {
            return XCTFail("expected a worktree failure, got \(result)")
        }
        XCTAssertTrue(message.contains("acme/widget"), message)
        XCTAssertTrue(index.links.isEmpty, "no link for a teleport that never happened")
        XCTAssertTrue(store.repos.isEmpty)
        XCTAssertTrue(provider.configs.isEmpty)
    }

    /// The worktree step must not block the main actor: `git fetch` has no timeout.
    func testWorktreeIsPreparedOffTheMainThread() async throws {
        let store = makeStore()
        let worktree = worktree
        let onMain = Flag()
        store.prepareTeleportWorktree = { _, _, _ in onMain.value = Thread.isMainThread; return worktree }

        _ = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        XCTAssertEqual(onMain.value, false)
    }

    // MARK: - Restore

    private func teleportSnapshot(tab: UUID, local: UUID) -> SessionSnapshot {
        SessionSnapshot(
            sessions: [.init(
                id: tab, title: title, workingDirectory: checkout, transcriptDirectory: worktree,
                pinnedConversationID: local, activity: "busy", agent: .claude,
                cloudSessionID: cloudID.rawValue
            )],
            selectedSessionID: tab, sessionCounter: 1
        )
    }

    func testRestoreWithoutTranscriptReteleports() throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let store = makeStore(persistence: persistence, provider: provider)
        var asked: [URL] = []
        store.transcriptFileExists = { asked.append($0); return false }

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        XCTAssertEqual(asked.map(\.lastPathComponent), ["\(local.uuidString.lowercased()).jsonl"])
        XCTAssertEqual(asked.first?.deletingLastPathComponent().lastPathComponent,
                       ClaudeSession.encodedProjectDirName(for: worktree))
        let input = try XCTUnwrap(provider.configs.last?.initialInput)
        XCTAssertTrue(input.hasPrefix(teleportPrefix(local)), input)
        XCTAssertEqual(provider.configs.last?.workingDirectory, worktree)
        XCTAssertEqual(store.pendingPrompts[tab]?.text, "/rename Field-level encryption options")
        XCTAssertEqual(store.repos.first?.sessions.first?.cloudSessionID, cloudID)
    }

    func testRestoreWithTranscriptResumes() throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let store = makeStore(persistence: persistence, provider: provider)
        store.transcriptFileExists = { _ in true }

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        let input = try XCTUnwrap(provider.configs.last?.initialInput)
        XCTAssertTrue(input.hasPrefix("claude --resume \(local.uuidString.lowercased())"), input)
        XCTAssertNil(store.pendingPrompts[tab], "nothing is typed into a resumed teleport tab")
        XCTAssertEqual(store.repos.first?.sessions.first?.cloudSessionID, cloudID, "kept for the next restore")
    }

    /// The teleport is still running in its daemon, so nothing is typed to start it — but the
    /// `/rename` queued last run died with that run and is owed again.
    func testRestoreOfALiveUnmaterialisedTabQueuesOnlyTheRename() throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let store = SessionStore(provider: provider, persistence: persistence, daemonControl: LiveDaemons())
        store.titleResolver = { _, _, done in done(nil) }
        store.transcriptFileExists = { _ in false }

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        XCTAssertFalse((provider.configs.last?.initialInput ?? "").contains("--teleport"))
        XCTAssertEqual(store.pendingPrompts[tab]?.text, "/rename Field-level encryption options")
    }

    /// M4. An adopted teleport tab that has not materialised is never sent `/reload-plugins`:
    /// only `/rename` is ever typed into a teleported session — not while the rename is queued,
    /// and not after it expired unsent either.
    func testAnUnmaterialisedAdoptedTeleportTabIsNeverSentReloadPlugins() throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let store = SessionStore(provider: CapturingProvider(), persistence: persistence, daemonControl: LiveDaemons())
        store.titleResolver = { _, _, done in done(nil) }
        store.transcriptFileExists = { _ in false }
        store.appIsActive = { true }
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        store.armPluginReload(pluginChanged: true)
        store.selectedSessionID = tab
        store.applyRegistryForTesting([tab: SessionStatus(activity: .idle)])
        XCTAssertEqual(store.pluginReloadsDue(), [], "the rename is still queued")

        let later = Date().addingTimeInterval(SessionStore.teleportRenameWindow + 60)
        store.now = { later }
        store.flushPendingResumePromptsForTesting()
        XCTAssertNil(store.pendingPrompts[tab], "the rename expired unsent")
        XCTAssertEqual(store.pluginReloadsDue(), [], "still no transcript, so still nothing but /rename")

        store.transcriptFileExists = { _ in true }
        XCTAssertEqual(store.pluginReloadsDue(), [tab], "once materialised it is an ordinary tab")
    }

    /// What the index holds for the fixture's cloud session.
    private func storedSession() -> StoredCloudSession {
        StoredCloudSession(
            summary: CloudSessionSummary(
                id: cloudID, title: title, repo: "acme/widget", branch: "claude/encryption",
                baseRevision: nil, state: .idle, createdAt: Date(timeIntervalSince1970: 0),
                updatedAt: Date(timeIntervalSince1970: 0), origin: nil),
            owners: [SessionStore.builtInClaudeAccountID], lastSequence: nil, projectPath: checkout,
            textAsOf: nil, links: [])
    }

    /// H7. The worktree was deleted before the transcript was written. Falling back to the
    /// project directory would resume an empty session in the user's main checkout; instead the
    /// worktree is made again from the tab's checkout and the tab teleports there.
    func testRestoreWithDeletedWorktreeRecreatesItAndTeleportsThere() async throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let index = LinkRecordingIndex()
        index.sessions = [storedSession()]
        let reporter = SpyReporter()
        let store = makeStore(persistence: persistence, provider: provider, index: index, reporter: reporter)
        store.transcriptFileExists = { _ in false }
        let log = PrepareLog()
        let rebuilt = worktree + "-2"
        store.prepareTeleportWorktree = { checkout, plan, preferred in
            log.record(checkout, plan, preferred)
            return rebuilt
        }
        let worktree = worktree

        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))
        XCTAssertTrue(provider.configs.isEmpty, "no terminal at all until the worktree is back")
        await store.settleTeardownsForTesting()

        XCTAssertEqual(log.calls.count, 1)
        let call = try XCTUnwrap(log.calls.first)
        XCTAssertEqual(call.checkout, checkout, "made from the tab's own checkout")
        XCTAssertEqual(call.preferred, worktree, "at the lost path when it is free")
        XCTAssertEqual(call.plan.repo, "acme/widget")
        XCTAssertEqual(call.plan.branch, "claude/encryption")
        XCTAssertEqual(call.plan.cloudID, cloudID)

        XCTAssertEqual(provider.configs.count, 1)
        let config = try XCTUnwrap(provider.configs.first)
        XCTAssertEqual(config.workingDirectory, rebuilt)
        let input = try XCTUnwrap(config.initialInput)
        XCTAssertTrue(input.hasPrefix(teleportPrefix(local)), input)
        XCTAssertEqual(store.pendingPrompts[tab]?.text, "/rename Field-level encryption options")

        let session = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == tab })
        XCTAssertEqual(session.transcriptDirectory, rebuilt)
        XCTAssertEqual(session.workingDirectory, checkout)
        XCTAssertEqual(persistence.stored?.sessions.first?.transcriptDirectory, rebuilt)
        let link = try XCTUnwrap(index.links.last)
        XCTAssertEqual(link.worktreePath, rebuilt)
        XCTAssertEqual(link.localConversationID, local)
        XCTAssertEqual(link.checkoutPath, checkout)
        XCTAssertTrue(reporter.errors.isEmpty)
    }

    /// H7. git cannot make the worktree: the tab stays, inert, and says why. Nothing is typed
    /// anywhere, and the lost path is kept so the next launch tries again.
    func testRestoreWhoseWorktreeCannotBeRecreatedTypesNothing() async throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let index = LinkRecordingIndex()
        index.sessions = [storedSession()]
        let reporter = SpyReporter()
        let store = makeStore(persistence: persistence, provider: provider, index: index, reporter: reporter)
        store.transcriptFileExists = { _ in false }
        store.prepareTeleportWorktree = { _, _, _ in throw TeleportWorktreeError.gitFailed("git fetch gh exited 128: no network") }
        let worktree = worktree

        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))
        await store.settleTeardownsForTesting()

        XCTAssertTrue(provider.configs.isEmpty, "no shell, so nothing typed into one")
        XCTAssertNil(store.pendingPrompts[tab])
        XCTAssertTrue(index.links.isEmpty)
        XCTAssertEqual(reporter.errors.count, 1)
        guard case .agentFailed(_, let why)? = reporter.errors.first else {
            return XCTFail("expected agentFailed, got \(reporter.errors)")
        }
        XCTAssertTrue(why.contains("no network"), why)
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == tab }?.transcriptDirectory, worktree)
        XCTAssertEqual(persistence.stored?.sessions.first?.transcriptDirectory, worktree)
    }

    /// H7. A session the index no longer holds has no repo to make a worktree of.
    func testRestoreOfAnUnknownCloudSessionReportsInsteadOfPreparing() async {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let reporter = SpyReporter()
        let store = makeStore(persistence: persistence, provider: provider, reporter: reporter)
        store.transcriptFileExists = { _ in false }
        let prepared = Flag()
        store.prepareTeleportWorktree = { _, _, _ in prepared.value = true; return "/nowhere" }
        let worktree = worktree

        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))
        await store.settleTeardownsForTesting()

        XCTAssertNil(prepared.value)
        XCTAssertTrue(provider.configs.isEmpty)
        XCTAssertEqual(reporter.errors.count, 1)
    }

    /// H7. Restart Terminal on a tab whose rebuild failed tries the rebuild again.
    func testRestartTerminalRetriesALostWorktree() async throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let index = LinkRecordingIndex()
        index.sessions = [storedSession()]
        let store = makeStore(persistence: persistence, provider: provider, index: index)
        store.transcriptFileExists = { _ in false }
        store.prepareTeleportWorktree = { _, _, _ in throw TeleportWorktreeError.gitFailed("offline") }
        let worktree = worktree
        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))
        await store.settleTeardownsForTesting()
        XCTAssertTrue(provider.configs.isEmpty)

        store.prepareTeleportWorktree = { _, _, _ in worktree }
        store.teleportWorktreeExists = { $0 != worktree }
        _ = store.respawnSurface(for: tab)
        await store.settleTeardownsForTesting()

        let config = try XCTUnwrap(provider.configs.last)
        XCTAssertEqual(config.workingDirectory, worktree)
        XCTAssertTrue((config.initialInput ?? "").hasPrefix(teleportPrefix(local)))
    }

    /// ⌘⇧T goes through `resumeExisting`, which applies the same rule.
    func testReopenedTeleportTabWithoutTranscriptReteleports() async throws {
        let provider = CapturingProvider()
        let store = makeStore(provider: provider)
        store.transcriptFileExists = { _ in false }
        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()
        let local = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id }).pinnedConversationID
        store.closeSession(id)
        provider.configs.removeAll()

        store.reopenLastClosed(directoryExists: { _ in true })
        await store.settleTeardownsForTesting()

        let input = try XCTUnwrap(provider.configs.last?.initialInput)
        XCTAssertTrue(input.hasPrefix(teleportPrefix(local)), input)
        XCTAssertEqual(store.pendingPrompts[id]?.text, "/rename Field-level encryption options")
    }

    // MARK: - Fix round 1

    private struct Display: DisplayInspecting { var isDrawable: Bool }

    /// I1. A tab restored while the display could not draw comes up inert; Restart Terminal
    /// rebuilds it through `makeAttachSurface`, which must teleport again rather than type
    /// `claude --session-id` and start an empty conversation under the pinned id.
    func testRespawnOfAnUnmaterialisedTabTeleportsAgain() throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let store = makeStore(persistence: persistence, provider: provider)
        store.display = Display(isDrawable: false)
        XCTAssertFalse(store.ensureTerminalCreatable(.never))
        // Restored as materialised, so restore queues nothing: the rename below is respawn's.
        store.transcriptFileExists = { _ in true }
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        XCTAssertNil(store.pendingPrompts[tab])
        store.transcriptFileExists = { _ in false }
        store.display = Display(isDrawable: true)
        provider.configs.removeAll()

        _ = store.respawnSurface(for: tab)

        let input = try XCTUnwrap(provider.configs.last?.initialInput)
        XCTAssertTrue(input.hasPrefix(teleportPrefix(local)), input)
        XCTAssertEqual(store.pendingPrompts[tab]?.text, "/rename Field-level encryption options")
    }

    /// M1. The worktree is gone, so the tab resumes in the main checkout; "Keep going" there would
    /// be a model turn in the checkout the worktree exists to protect.
    func testKeepGoingIsNeverQueuedForAnUnmaterialisedTabWhoseWorktreeIsGone() {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let preferences = PreferencesStore(persistence: PreferencesStoreTests.MemoryPersistence())
        preferences.autoResumesRunningSessions = true
        let store = makeStore(preferences: preferences, persistence: persistence)
        store.transcriptFileExists = { _ in false }
        let worktree = worktree

        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))

        XCTAssertNil(store.pendingPrompts[tab])
    }

    /// M2. The teleport reports busy while it loads; that must not cancel the rename that
    /// materialises it.
    func testBusyTransitionKeepsTheTeleportRename() async throws {
        let store = makeStore()
        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        store.cancelSupersededPromptsForTesting([
            StatusTransition(id: id, old: nil, new: SessionStatus(activity: .busy)),
            StatusTransition(id: id, old: nil, new: SessionStatus(activity: .waiting)),
        ])

        XCTAssertEqual(store.pendingPrompts[id]?.text, "/rename Field-level encryption options")
    }

    /// M3. A rename before materialisation is the user's name, and their `/rename` materialises
    /// the transcript just as well; the original title must not be typed over it afterwards.
    func testUserRenameReplacesTheTeleportRename() async throws {
        let store = makeStore()
        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        XCTAssertTrue(store.rename(id, to: "Mine"))

        XCTAssertNil(store.pendingPrompts[id], "the stale /rename is gone")
        XCTAssertEqual(store.pendingRenamesForTesting[id], "Mine")
    }

    // MARK: - Final fix wave: a teleport never runs in the main checkout (I1)

    /// Restore, transcript written, worktree gone: the worktree comes back at its own path, where
    /// `--resume` finds the transcript — never `claude --resume` in the checkout.
    func testRestoreWithTranscriptAndDeletedWorktreeRecreatesItAndResumesThere() async throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = teleportSnapshot(tab: tab, local: local)
        let provider = CapturingProvider()
        let index = LinkRecordingIndex()
        index.sessions = [storedSession()]
        let reporter = SpyReporter()
        let store = makeStore(persistence: persistence, provider: provider, index: index, reporter: reporter)
        store.transcriptFileExists = { _ in true }
        let log = PrepareLog()
        let worktree = worktree
        store.prepareTeleportWorktree = { checkout, plan, preferred in
            log.record(checkout, plan, preferred)
            return preferred ?? "/unexpected"
        }

        XCTAssertTrue(store.restore(directoryExists: { $0 != worktree }))
        XCTAssertTrue(provider.configs.isEmpty, "no terminal until the worktree is back")
        await store.settleTeardownsForTesting()

        XCTAssertEqual(log.calls.map(\.preferred), [worktree])
        XCTAssertFalse(provider.configs.contains { $0.workingDirectory == checkout }, "never in the checkout")
        let config = try XCTUnwrap(provider.configs.last)
        XCTAssertEqual(config.workingDirectory, worktree)
        let input = try XCTUnwrap(config.initialInput)
        XCTAssertTrue(input.hasPrefix("claude --resume \(local.uuidString.lowercased())"), input)
        XCTAssertNil(store.pendingPrompts[tab], "nothing is typed into a resumed teleport tab")
        XCTAssertTrue(reporter.errors.isEmpty)
    }

    /// A teleport tab filed in its own checkout (an older build's fallback) has lost its worktree
    /// as surely as one whose directory is gone: it gets a fresh one, never a shell in the checkout.
    func testRestoreOfATeleportTabFiledInItsCheckoutMakesAWorktree() async throws {
        let tab = UUID(), local = UUID()
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: tab, title: title, workingDirectory: checkout, transcriptDirectory: checkout,
                pinnedConversationID: local, activity: "busy", agent: .claude,
                cloudSessionID: cloudID.rawValue
            )],
            selectedSessionID: tab, sessionCounter: 1
        )
        let provider = CapturingProvider()
        let index = LinkRecordingIndex()
        index.sessions = [storedSession()]
        let store = makeStore(persistence: persistence, provider: provider, index: index)
        store.transcriptFileExists = { _ in true }
        let worktree = worktree
        store.prepareTeleportWorktree = { _, _, _ in worktree }

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.settleTeardownsForTesting()

        XCTAssertFalse(provider.configs.contains { $0.workingDirectory == checkout }, "never in the checkout")
        XCTAssertEqual(provider.configs.last?.workingDirectory, worktree)
    }

    /// The same for a checkout opened through a link: the tab is filed under the link, and claude
    /// reports the folder. Read as two places, the checkout passes for a worktree of its own.
    func testATeleportTabInACheckoutOpenedThroughALinkMakesAWorktree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("teleport link \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real"), link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        for transcript in [true, false] {
            let persistence = FakePersistence()
            persistence.stored = SessionSnapshot(
                sessions: [.init(
                    id: UUID(), title: title, workingDirectory: link.path, transcriptDirectory: real.path,
                    pinnedConversationID: UUID(), agent: .claude, cloudSessionID: cloudID.rawValue
                )],
                selectedSessionID: nil, sessionCounter: 1
            )
            let provider = CapturingProvider(), index = LinkRecordingIndex()
            index.sessions = [storedSession()]
            let store = makeStore(persistence: persistence, provider: provider, index: index)
            store.transcriptFileExists = { _ in transcript }

            XCTAssertTrue(store.restore(directoryExists: { _ in true }))
            await store.settleTeardownsForTesting()

            XCTAssertEqual(provider.configs.map(\.workingDirectory), [worktree], "transcript: \(transcript)")
        }
    }

    /// ⌘⇧T (and the phone's reopen) go through `resumeExisting`: a reopened teleport tab whose
    /// worktree is gone gets it back, transcript or not.
    func testReopenOfATeleportTabWhoseWorktreeIsGoneRebuildsIt() async throws {
        for transcript in [true, false] {
            let provider = CapturingProvider()
            let index = LinkRecordingIndex()
            index.sessions = [storedSession()]
            let store = makeStore(provider: provider, index: index)
            store.transcriptFileExists = { _ in transcript }
            let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()
            let local = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id }).pinnedConversationID
            store.closeSession(id)
            provider.configs.removeAll()
            let log = PrepareLog()
            store.prepareTeleportWorktree = { checkout, plan, preferred in
                log.record(checkout, plan, preferred)
                return preferred ?? "/unexpected"
            }
            let worktree = worktree

            store.reopenLastClosed(directoryExists: { $0 != worktree })
            await store.settleTeardownsForTesting()

            XCTAssertEqual(log.calls.map(\.preferred), [worktree], "transcript: \(transcript)")
            XCTAssertFalse(provider.configs.contains { $0.workingDirectory == checkout }, "transcript: \(transcript)")
            let config = try XCTUnwrap(provider.configs.last, "transcript: \(transcript)")
            XCTAssertEqual(config.workingDirectory, worktree)
            let input = config.initialInput ?? ""
            XCTAssertTrue(
                input.hasPrefix(transcript ? "claude --resume \(local.uuidString.lowercased())" : teleportPrefix(local)),
                "transcript: \(transcript): \(input)")
        }
    }

    /// ⌘K's linked `.resume` of a teleported conversation whose worktree is gone, when the
    /// worktree cannot be made again: reported, and nothing runs anywhere.
    func testLinkedResumeWhoseWorktreeCannotBeRecreatedRunsNothing() async throws {
        let provider = CapturingProvider()
        let index = LinkRecordingIndex()
        index.sessions = [storedSession()]
        let reporter = SpyReporter()
        let store = makeStore(provider: provider, index: index, reporter: reporter)
        store.transcriptFileExists = { _ in true }
        store.prepareTeleportWorktree = { _, _, _ in throw TeleportWorktreeError.gitFailed("offline") }
        let local = UUID()
        let worktree = worktree

        let id = store.openConversation(
            .resume(
                conversationID: local.uuidString.lowercased(), projectPath: checkout, title: title,
                agent: .claude, workingDirectory: worktree, transcriptPath: "",
                accountID: SessionStore.builtInClaudeAccountID, cloudSessionID: cloudID
            ),
            directoryExists: { $0 != worktree }
        )
        await store.settleTeardownsForTesting()

        XCTAssertNotNil(id)
        XCTAssertTrue(provider.configs.isEmpty, "no shell, in the checkout or anywhere")
        XCTAssertEqual(reporter.errors.count, 1)
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.transcriptDirectory, worktree)
    }

    /// I3. An untitled cloud session still materialises: the tab and its `/rename` use the
    /// fallback title, since `/rename` with nothing after it is never typed.
    func testUntitledSessionTeleportsUnderAFallbackTitleAndIsRenamed() async throws {
        let store = makeStore()
        let untitled = TeleportPlan(
            cloudID: cloudID, accountID: SessionStore.builtInClaudeAccountID, title: "",
            repo: "acme/widget", branch: nil, checkout: checkout
        )
        let id = try await store.openTeleport(untitled, checkout: checkout, selecting: true).get()

        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.title, "acme/widget · encrypt1")
        XCTAssertEqual(store.pendingPrompts[id]?.text, "/rename acme/widget · encrypt1")
    }

    /// I4. A fetch that never answers fails the teleport after the deadline, and the session's
    /// in-flight entry goes with it, so the next Return can try again.
    func testAHungFetchFailsTheTeleportAndClearsTheInFlightEntry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TeleportLaunchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = try TeleportWorktreeTests.hangingGit(in: directory)
        let store = makeStore()
        store.prepareTeleportWorktree = { checkout, plan, preferred in
            try TeleportWorktree.prepare(
                checkout: checkout, repo: plan.repo, branch: plan.branch, shortID: plan.cloudID.shortID,
                preferredPath: preferred, git: ShellGit(networkTimeout: 0.3, command: [fake])
            )
        }

        let result = await store.teleport(plan(), checkout: directory.path, selecting: true)

        XCTAssertEqual(result, .failure(.worktree("git fetch timed out after 0.3 s")))
        XCTAssertTrue(store.teleportsInFlight.isEmpty)
        XCTAssertTrue(store.repos.isEmpty)
    }

    // MARK: - Snapshot

    func testSnapshotDecodesWithoutCloudField() throws {
        let id = UUID()
        let json = """
        {"sessions":[{"id":"\(id.uuidString)","title":"a","workingDirectory":"/w"}],"sessionCounter":1}
        """
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.sessions.first?.id, id)
        XCTAssertNil(snapshot.sessions.first?.cloudSessionID)
    }

    func testSnapshotRoundTripsCloudField() async throws {
        let persistence = FakePersistence()
        let store = makeStore(persistence: persistence)
        let id = try await store.openTeleport(plan(), checkout: checkout, selecting: true).get()

        let stored = try XCTUnwrap(persistence.stored)
        XCTAssertEqual(stored.sessions.first { $0.id == id }?.cloudSessionID, cloudID.rawValue)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(stored))
        XCTAssertEqual(decoded, stored)

        let restored = makeStore(persistence: persistence)
        restored.transcriptFileExists = { _ in true }
        XCTAssertTrue(restored.restore(directoryExists: { _ in true }))
        XCTAssertEqual(restored.repos.flatMap(\.sessions).first { $0.id == id }?.cloudSessionID, cloudID)
    }
}
