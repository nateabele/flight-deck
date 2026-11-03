import XCTest
import IntakeKit
import FleetKit
import SQLite3
@testable import FlightDeck

/// Conversations move between account homes and never stay in two of them, the index follows
/// every move, and a search result resumes under the account whose home holds it.
///
/// The regression: on 2026-11-02 "Bend Ideas" was found by ⌘K but opened empty. Its transcript
/// was in `~/.claude`, the project's login was a second account, and `claude --resume` looks
/// only in its own home, so it silently started a fresh session under the same id.
@MainActor
final class TranscriptMoveTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-transcript-move-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func dir(_ name: String) -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func message(_ text: String, conversation: String) -> IndexedMessage {
        IndexedMessage(conversationID: conversation, role: .user, text: text,
                       timestamp: Date(timeIntervalSince1970: 1_800_000_000), offset: 0)
    }

    private func ref(_ url: URL, conversation: String, home: URL, project: String,
                     modified: Date = Date()) -> TranscriptRef {
        TranscriptRef(url: url, projectPath: project, accountHome: home, workingDirectory: project,
                      conversationID: conversation, agent: .claude, provenance: nil, indexedName: nil,
                      modified: modified)
    }

    // MARK: - The index

    func testRecordMoveRepointsHitsAndLogsTheMove() throws {
        let index = try SQLiteSearchIndex(at: root.appendingPathComponent("index.sqlite"))
        let a = dir("a"), b = dir("b")
        let old = a.appendingPathComponent("projects/-w/c1.jsonl").path
        let new = b.appendingPathComponent("projects/-w/c1.jsonl").path
        try index.ingest([message("bend has interaction combinators", conversation: "c1")],
                         for: ref(URL(fileURLWithPath: old), conversation: "c1", home: a, project: "/w"), offset: 10)

        let move = TranscriptMove(conversationID: "c1", agent: "claude", fromHome: a.path, toHome: b.path,
                                  fromPath: old, toPath: new,
                                  movedAt: Date(timeIntervalSince1970: 1_800_000_000), reason: "resume")
        try index.recordMove(move, files: [MovedTranscript(from: old, to: new)])

        let hits = try index.search(FTS5Query.match(for: "combinators")!, projects: ["/w"], limit: 10)
        XCTAssertEqual(hits.map(\.transcriptPath), [new], "the hit names the file where it is now")
        let current = try XCTUnwrap(index.currentTranscript(forConversation: "c1"))
        XCTAssertEqual(current.path, new)
        XCTAssertEqual(current.accountHome, b.path)
        XCTAssertEqual(index.readOffset(for: URL(fileURLWithPath: new)), 10, "not re-read from the top")
        XCTAssertEqual(try index.moves(forConversation: "c1"), [move])
    }

    /// An older build copied instead of moving, so the same conversation is on disk twice.
    /// Only the newer copy answers search, and it is the one resume picks.
    func testAStaleTwinAnswersNothingAndTheNewerCopyIsCurrent() throws {
        let index = try SQLiteSearchIndex(at: root.appendingPathComponent("index.sqlite"))
        let a = dir("a"), b = dir("b")
        let stale = a.appendingPathComponent("projects/-w/c1.jsonl")
        let fresh = b.appendingPathComponent("projects/-w/c1.jsonl")
        try index.ingest([message("bend ideas", conversation: "c1")],
                         for: ref(stale, conversation: "c1", home: a, project: "/w",
                                  modified: Date(timeIntervalSince1970: 1_000)), offset: 5)
        try index.ingest([message("bend ideas", conversation: "c1")],
                         for: ref(fresh, conversation: "c1", home: b, project: "/w",
                                  modified: Date(timeIntervalSince1970: 2_000)), offset: 5)

        let hits = try index.search(FTS5Query.match(for: "bend")!, projects: ["/w"], limit: 10)
        XCTAssertEqual(hits.map(\.transcriptPath), [fresh.path])
        XCTAssertEqual(try index.currentTranscript(forConversation: "c1")?.path, fresh.path)
        XCTAssertEqual(try index.transcriptLocation(forConversation: "c1")?.transcriptPath, fresh.path)
    }

    /// A live runtime's ref names its agent's built-in home whatever account the tab runs as,
    /// so a live ingest must not record a home.
    func testALiveIngestRecordsNoAccountHome() throws {
        let index = try SQLiteSearchIndex(at: root.appendingPathComponent("index.sqlite"))
        let file = dir("second").appendingPathComponent("projects/-w/c1.jsonl")
        try index.ingest([message("live", conversation: "c1")],
                         for: ref(file, conversation: "c1", home: AgentID.claude.builtInHome, project: "/w"),
                         offset: nil)
        XCTAssertNil(try index.currentTranscript(forConversation: "c1")?.accountHome)
    }

    /// The index file is rebuilt on any schema change; the move log is the one thing a re-walk
    /// cannot derive, so it is carried into the new file.
    func testTheMoveLogSurvivesASchemaRebuild() throws {
        let url = root.appendingPathComponent("index.sqlite")
        let move = TranscriptMove(conversationID: "c1", agent: "claude", fromHome: "/a", toHome: "/b",
                                  fromPath: "/a/x.jsonl", toPath: "/b/x.jsonl",
                                  movedAt: Date(timeIntervalSince1970: 1_800_000_000), reason: "rollover")
        do {
            let index = try SQLiteSearchIndex(at: url)
            try index.recordMove(move, files: [])
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE meta SET value = '1' WHERE key = 'schema_version'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let rebuilt = try SQLiteSearchIndex(at: url)
        XCTAssertEqual(try rebuilt.moves(forConversation: "c1"), [move])
    }

    // MARK: - The resolver

    private struct Pool {
        let preferences: PreferencesStore
        let ledger: CapacityLedger
        let resolver: AccountResolver
        let first: AgentAccount
        let second: AgentAccount
        let project: URL
    }

    private func pool() -> Pool {
        let first = AgentAccount(agent: .claude, displayName: "First", home: dir("first"))
        let second = AgentAccount(agent: .claude, displayName: "Second", home: dir("second"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [
            .pool(AccountPool(id: "team", label: "Team", agent: .claude, members: [first, second])),
        ])
        let project = dir("project")
        preferences.preferences.storedProjectSettings = [project.path: ProjectSettings(accounts: [.claude: .pool("team")])]
        let fixed = Date()
        let ledger = CapacityLedger(now: { fixed })
        ledger.configure(pools: preferences.effectivePools,
                         accounts: preferences.preferences.accounts.map(CapacityPreferences.accountRef))
        return Pool(preferences: preferences, ledger: ledger,
                    resolver: AccountResolver(preferences: preferences, ledger: ledger),
                    first: first, second: second, project: project)
    }

    private func reading(_ account: AgentAccount, _ utilization: Double) -> UsageReading {
        UsageReading(account: CapacityPreferences.accountRef(account),
                     windows: [UsageWindow(name: "5h", utilization: utilization, resetsAt: nil)],
                     readAt: Date(), source: "test", hardRejection: false)
    }

    func testResumePlanKeepsAnOwnerUnderItsHardLimit() {
        let p = pool()
        p.ledger.ingest(reading(p.first, 0.9))    // past soft: a NEW tab would pick second
        p.ledger.ingest(reading(p.second, 0.1))
        XCTAssertEqual(p.resolver.resumePlan(agent: .claude, project: p.project.path, owner: p.first), .inPlace(nil))
    }

    func testResumePlanMovesASpentOwnerToThePoolsNextMember() {
        let p = pool()
        p.ledger.ingest(reading(p.first, 0.99))
        p.ledger.ingest(reading(p.second, 0.1))
        guard case .rollOver(let next, _) = p.resolver.resumePlan(agent: .claude, project: p.project.path, owner: p.first)
        else { return XCTFail("expected a move") }
        XCTAssertEqual(next.id, p.second.id)
    }

    func testResumePlanWithEveryMemberSpentStaysAndSaysSo() {
        let p = pool()
        p.ledger.ingest(reading(p.first, 0.99))
        p.ledger.ingest(reading(p.second, 0.99))
        XCTAssertEqual(p.resolver.resumePlan(agent: .claude, project: p.project.path, owner: p.first),
                       .inPlace(.noHeadroom(pool: "Team", account: "First")))
    }

    // MARK: - Resuming a search result

    private final class Provider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { configs.append(config); return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class Reporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    private func store(_ preferences: PreferencesStore, resolver: AccountResolver?) throws -> (SessionStore, Provider, SQLiteSearchIndex) {
        let provider = Provider()
        let store = SessionStore(provider: provider, persistence: nil, preferences: preferences)
        store.titleResolver = { _, _, done in done(nil) }
        store.launchFailureReporter = Reporter()
        store.accountResolver = resolver
        let index = try SQLiteSearchIndex(at: root.appendingPathComponent("index-\(UUID().uuidString).sqlite"))
        store.searchIndex = index
        return (store, provider, index)
    }

    /// A claude transcript for `id` under `home`, indexed as the walk would find it.
    @discardableResult
    private func transcript(_ id: UUID, in home: URL, project: URL, index: SQLiteSearchIndex,
                            modified: Date = Date()) throws -> URL {
        let url = ClaudeSession.transcriptURL(sessionID: id, workingDirectory: project.path,
                                              projectsRoot: home.appendingPathComponent("projects"))
        try write("{\"turn\":1}\n", to: url)
        try index.ingest([message("bend ideas", conversation: id.uuidString.lowercased())],
                         for: ref(url, conversation: id.uuidString.lowercased(), home: home,
                                  project: project.path, modified: modified), offset: 11)
        return url
    }

    private func resume(_ id: UUID, project: URL, transcriptPath: String, in store: SessionStore) -> Session? {
        let opened = store.openConversation(.resume(
            conversationID: id.uuidString.lowercased(), projectPath: project.path, title: "Bend Ideas",
            agent: .claude, workingDirectory: project.path, transcriptPath: transcriptPath
        ), directoryExists: { _ in true })
        return store.repos.flatMap(\.sessions).first { $0.id == opened }
    }

    /// The regression itself: the project names Second, the conversation is in First's home.
    func testAConversationResumesUnderTheAccountWhoseHomeHoldsIt() throws {
        let first = AgentAccount(agent: .claude, displayName: "First", home: dir("first"))
        let second = AgentAccount(agent: .claude, displayName: "Second", home: dir("second"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [.account(first), .account(second)])
        let project = dir("project")
        preferences.preferences.storedProjectSettings = [project.path: ProjectSettings(accounts: [.claude: .account(second.id)])]
        let (store, provider, index) = try store(preferences, resolver: AccountResolver(
            preferences: preferences, ledger: CapacityLedger(now: { Date() })))
        let id = UUID()
        let file = try transcript(id, in: first.home, project: project, index: index)

        let tab = try XCTUnwrap(resume(id, project: project, transcriptPath: file.path, in: store))

        XCTAssertEqual(tab.accountID, first.id, "the owner, not the project's login")
        XCTAssertEqual(provider.configs.last?.environmentVariables["CLAUDE_CONFIG_DIR"], first.home.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "nothing moved")
        XCTAssertEqual(try index.moves(forConversation: id.uuidString.lowercased()), [])
    }

    /// The owner is over its hard limit and the project's pool has another member with room:
    /// the conversation moves into that member's home and resumes there. One copy remains.
    func testASpentOwnerHandsTheConversationToThePoolsNextMember() throws {
        let p = pool()
        p.ledger.ingest(reading(p.first, 0.99))
        p.ledger.ingest(reading(p.second, 0.1))
        let (store, provider, index) = try store(p.preferences, resolver: p.resolver)
        let id = UUID()
        let file = try transcript(id, in: p.first.home, project: p.project, index: index)

        let tab = try XCTUnwrap(resume(id, project: p.project, transcriptPath: file.path, in: store))

        let moved = ClaudeSession.transcriptURL(sessionID: id, workingDirectory: p.project.path,
                                                projectsRoot: p.second.home.appendingPathComponent("projects"))
        XCTAssertEqual(tab.accountID, p.second.id)
        XCTAssertEqual(provider.configs.last?.environmentVariables["CLAUDE_CONFIG_DIR"], p.second.home.path)
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "{\"turn\":1}\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "moved, never copied")
        let log = try index.moves(forConversation: id.uuidString.lowercased())
        XCTAssertEqual(log.map(\.reason), ["resume"])
        XCTAssertEqual(log.first?.toPath, moved.path)
        XCTAssertEqual(try index.currentTranscript(forConversation: id.uuidString.lowercased())?.path, moved.path)
        XCTAssertEqual(store.accountResolver?.leases(heldBy: tab.id).map(\.account.id), [p.second.id])
    }

    /// Not spent: it stays on its owner, and the owner's lease is taken, even though a new tab
    /// would go to Second.
    func testAnOwnerPastSoftButUnderHardKeepsItsConversation() throws {
        let p = pool()
        p.ledger.ingest(reading(p.first, 0.9))
        p.ledger.ingest(reading(p.second, 0.1))
        let (store, _, index) = try store(p.preferences, resolver: p.resolver)
        let id = UUID()
        let file = try transcript(id, in: p.first.home, project: p.project, index: index)

        let tab = try XCTUnwrap(resume(id, project: p.project, transcriptPath: file.path, in: store))

        XCTAssertEqual(tab.accountID, p.first.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(store.accountResolver?.leases(heldBy: tab.id).map(\.account.id), [p.first.id])
    }

    /// The result names a stale twin an older build left behind; the newer copy resumes.
    func testAResultNamingAStaleTwinResumesTheNewerCopy() throws {
        let first = AgentAccount(agent: .claude, displayName: "First", home: dir("first"))
        let second = AgentAccount(agent: .claude, displayName: "Second", home: dir("second"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [.account(first), .account(second)])
        let project = dir("project")
        let (store, _, index) = try store(preferences, resolver: AccountResolver(
            preferences: preferences, ledger: CapacityLedger(now: { Date() })))
        let id = UUID()
        let stale = try transcript(id, in: first.home, project: project, index: index,
                                   modified: Date(timeIntervalSince1970: 1_000))
        let fresh = try transcript(id, in: second.home, project: project, index: index,
                                   modified: Date(timeIntervalSince1970: 2_000))

        let tab = try XCTUnwrap(resume(id, project: project, transcriptPath: stale.path, in: store))

        XCTAssertEqual(tab.accountID, second.id)
        XCTAssertEqual(tab.transcriptPath, fresh.path)
    }

    /// The home belongs to a removed login: the project's login takes the conversation, moved
    /// into its home, rather than a tab on a home nobody can run as.
    func testAConversationInARemovedAccountsHomeMovesToTheProjectsLogin() throws {
        let gone = AgentAccount(agent: .claude, displayName: "Gone", home: dir("gone"), removedAt: Date())
        let kept = AgentAccount(agent: .claude, displayName: "Kept", home: dir("kept"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [.account(gone), .account(kept)])
        let project = dir("project")
        preferences.preferences.storedProjectSettings = [project.path: ProjectSettings(accounts: [.claude: .account(kept.id)])]
        let (store, _, index) = try store(preferences, resolver: AccountResolver(
            preferences: preferences, ledger: CapacityLedger(now: { Date() })))
        let id = UUID()
        let file = try transcript(id, in: gone.home, project: project, index: index)

        let tab = try XCTUnwrap(resume(id, project: project, transcriptPath: file.path, in: store))

        XCTAssertEqual(tab.accountID, kept.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ClaudeSession.transcriptURL(
            sessionID: id, workingDirectory: project.path,
            projectsRoot: kept.home.appendingPathComponent("projects")).path))
    }
}
