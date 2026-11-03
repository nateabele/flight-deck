import XCTest
import IntakeKit
import FleetKit
import SQLite3
@testable import FlightDeck

/// Cloud sessions in the search index: their tables, shared ownership, the search exemption
/// from the project filter, and that nothing on the transcript side can prune them.
final class SQLiteSearchIndexCloudTests: XCTestCase {
    private var directory: URL!
    private var url: URL!
    private var index: SQLiteSearchIndex!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-index-cloud-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("index.sqlite")
        index = try SQLiteSearchIndex(at: url)
    }

    override func tearDownWithError() throws {
        index = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func summary(
        _ id: String, title: String = "Fix the parser", repo: String? = "orchard/beacon",
        branch: String? = "main", state: CloudSessionState = .idle, updated: TimeInterval = 0
    ) -> CloudSessionSummary {
        CloudSessionSummary(
            id: CloudSessionID(rawValue: id), title: title, repo: repo, branch: branch,
            baseRevision: nil, state: state, createdAt: t0,
            updatedAt: t0.addingTimeInterval(updated), origin: nil
        )
    }

    private func cloudMessage(_ sequence: Int, _ text: String) -> CloudIndexedMessage {
        CloudIndexedMessage(
            sequence: sequence, role: .user, text: text,
            timestamp: t0.addingTimeInterval(TimeInterval(sequence))
        )
    }

    private func ingestLocal(_ text: String, project: String, conversation: String = "local1") throws {
        let source = directory.appendingPathComponent("\(conversation).jsonl")
        try index.ingest(
            [IndexedMessage(conversationID: conversation, role: .user, text: text, timestamp: t0, offset: 0)],
            for: TranscriptRef(
                url: source, projectPath: project, accountHome: directory,
                workingDirectory: project, conversationID: conversation, agent: .claude,
                provenance: nil, indexedName: nil, modified: t0
            ),
            offset: 1
        )
    }

    private func tables() throws -> Set<String> {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table'", -1, &statement, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(statement) }
        var names: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            names.insert(String(cString: sqlite3_column_text(statement, 0)))
        }
        return names
    }

    func testSchemaV5RebuildsV4File() throws {
        try ingestLocal("rename", project: "/w/fd")
        index = nil

        // Rewrite the file as a v4 one: no cloud tables, version 4.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        for sql in [
            "DROP TABLE cloud_session", "DROP TABLE cloud_session_account", "DROP TABLE cloud_link",
            "UPDATE meta SET value = '4' WHERE key = 'schema_version'",
        ] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(db)
        XCTAssertFalse(try tables().contains("cloud_session"))

        index = try SQLiteSearchIndex(at: url)
        index = nil

        let names = try tables()
        XCTAssertTrue(names.isSuperset(of: ["cloud_session", "cloud_session_account", "cloud_link"]))
        index = try SQLiteSearchIndex(at: url)
        XCTAssertEqual(
            try index.search(#""rename"*"#, projects: ["/w/fd"], limit: 10).count, 0,
            "a v4 file is discarded and rebuilt, not migrated"
        )
    }

    func testCloudHitsIgnoreProjectFilter() throws {
        try ingestLocal("tokenizer bug", project: "/a")
        try index.upsertCloudSessions([summary("cse_one")], account: "builtin:claude", listedAt: t0)
        try index.ingestCloudMessages(
            [cloudMessage(1, "tokenizer bug in the cloud")], for: CloudSessionID(rawValue: "cse_one"),
            lastSequence: 1, textAsOf: t0
        )

        let hits = try index.search(#""tokenizer"*"#, projects: ["/b"], limit: 10)

        XCTAssertEqual(hits.count, 1)
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.conversationID, "cse_one")
        XCTAssertEqual(hit.origin, .cloud)
        XCTAssertEqual(hit.repo, "orchard/beacon")
        XCTAssertEqual(hit.branch, "main")
        XCTAssertEqual(hit.cloudState, "idle")
        XCTAssertEqual(hit.projectPath, "")
        XCTAssertEqual(hit.conversationName, "Fix the parser")
        XCTAssertEqual(hit.offset, 1)
        XCTAssertEqual(hit.transcriptPath, "", "cloud:<id> is not a file and must not be pinned")

        // The local hit is still there for its own project, and still local.
        let local = try index.search(#""tokenizer"*"#, projects: ["/a"], limit: 10)
        XCTAssertEqual(Set(local.map(\.conversationID)), ["local1", "cse_one"])
        XCTAssertNil(local.first { $0.conversationID == "local1" }?.origin)

        // Cloud hits come back even when no project is in scope at all.
        XCTAssertEqual(try index.search(#""tokenizer"*"#, projects: [], limit: 10).map(\.conversationID), ["cse_one"])
    }

    func testSharedSessionSurvivesOneOwnerDropping() throws {
        let x = CloudSessionID(rawValue: "cse_x")
        try index.upsertCloudSessions([summary("cse_x")], account: "A", listedAt: t0)
        try index.upsertCloudSessions([summary("cse_x")], account: "B", listedAt: t0)
        try index.ingestCloudMessages([cloudMessage(1, "shared words")], for: x, lastSequence: 1, textAsOf: t0)
        XCTAssertEqual(try index.cloudSessions().first?.owners, ["A", "B"])

        try index.finishCloudListing(account: "A", listed: [])

        XCTAssertEqual(try index.cloudSessions().map(\.summary.id), [x])
        XCTAssertEqual(try index.cloudSessions().first?.owners, ["B"])
        XCTAssertEqual(try index.messageCount(forConversation: "cse_x"), 1)

        try index.finishCloudListing(account: "B", listed: [])

        XCTAssertEqual(try index.cloudSessions(), [])
        XCTAssertEqual(try index.messageCount(forConversation: "cse_x"), 0)
        XCTAssertNil(try index.conversationNames()["cse_x"])
        XCTAssertEqual(try index.search(#""shared"*"#, projects: [], limit: 10).count, 0)
    }

    /// H6. An owner key no current account has: its sole-owned sessions go, shared ones stay.
    func testRetainCloudOwnersDropsOwnersNoLongerPresent() throws {
        try index.upsertCloudSessions([summary("cse_a"), summary("cse_shared")], account: "A", listedAt: t0)
        try index.upsertCloudSessions([summary("cse_gone"), summary("cse_shared")], account: "gone", listedAt: t0)
        try index.ingestCloudMessages(
            [cloudMessage(1, "orphaned words")], for: CloudSessionID(rawValue: "cse_gone"), lastSequence: 1, textAsOf: t0)

        try index.retainCloudOwners(["A"])

        let stored = try index.cloudSessions()
        XCTAssertEqual(Set(stored.map(\.summary.id.rawValue)), ["cse_a", "cse_shared"])
        XCTAssertEqual(stored.first { $0.summary.id.rawValue == "cse_shared" }?.owners, ["A"])
        XCTAssertEqual(try index.messageCount(forConversation: "cse_gone"), 0)
        XCTAssertNil(try index.conversationNames()["cse_gone"])
        XCTAssertEqual(try index.search(#""orphaned"*"#, projects: [], limit: 10).count, 0)
    }

    func testAListedSessionKeepsItsOwner() throws {
        try index.upsertCloudSessions([summary("cse_x"), summary("cse_y")], account: "A", listedAt: t0)
        try index.finishCloudListing(account: "A", listed: [CloudSessionID(rawValue: "cse_x")])
        XCTAssertEqual(try index.cloudSessions().map(\.summary.id.rawValue), ["cse_x"])
    }

    func testIngestIsIdempotentPerSequence() throws {
        let id = CloudSessionID(rawValue: "cse_one")
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        let messages = [cloudMessage(1, "one"), cloudMessage(2, "two"), cloudMessage(3, "three")]

        try index.ingestCloudMessages(messages, for: id, lastSequence: 3, textAsOf: t0)
        try index.ingestCloudMessages(messages, for: id, lastSequence: 3, textAsOf: t0)

        XCTAssertEqual(try index.messageCount(forConversation: "cse_one"), 3)
        XCTAssertEqual(try index.cloudSessions().first?.lastSequence, 3)
        XCTAssertEqual(try index.search(#""two"*"#, projects: [], limit: 10).count, 1)
    }

    func testARevisedSequenceReplacesItsText() throws {
        let id = CloudSessionID(rawValue: "cse_one")
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        try index.ingestCloudMessages([cloudMessage(1, "draft")], for: id, lastSequence: 1, textAsOf: t0)
        try index.ingestCloudMessages([cloudMessage(1, "final")], for: id, lastSequence: 1, textAsOf: t0)

        XCTAssertEqual(try index.messageCount(forConversation: "cse_one"), 1)
        XCTAssertEqual(try index.search(#""draft"*"#, projects: [], limit: 10).count, 0)
        XCTAssertEqual(try index.search(#""final"*"#, projects: [], limit: 10).count, 1)
    }

    func testTextAsOfRoundTrips() throws {
        let id = CloudSessionID(rawValue: "cse_one")
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        XCTAssertNil(try index.cloudSessions().first?.textAsOf)
        XCTAssertNil(try index.cloudSessions().first?.lastSequence)

        let asOf = t0.addingTimeInterval(42)
        try index.ingestCloudMessages([cloudMessage(1, "x")], for: id, lastSequence: 1, textAsOf: asOf)
        XCTAssertEqual(try index.cloudSessions().first?.textAsOf, asOf)

        // A re-listing refreshes the summary but keeps what the sync learned locally.
        try index.upsertCloudSessions(
            [summary("cse_one", title: "Renamed", state: .running, updated: 100)], account: "A",
            listedAt: t0.addingTimeInterval(100)
        )
        let stored = try XCTUnwrap(try index.cloudSessions().first)
        XCTAssertEqual(stored.textAsOf, asOf)
        XCTAssertEqual(stored.lastSequence, 1)
        XCTAssertEqual(stored.summary.title, "Renamed")
        XCTAssertEqual(stored.summary.state, .running)
        XCTAssertEqual(try index.conversationNames()["cse_one"]?.name, "Renamed")
    }

    func testProjectPathFilesTheSessionAndItsHits() throws {
        let id = CloudSessionID(rawValue: "cse_one")
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        try index.ingestCloudMessages([cloudMessage(1, "matched")], for: id, lastSequence: 1, textAsOf: t0)
        XCTAssertEqual(try index.conversationNames()["cse_one"], IndexedConversation(name: "Fix the parser", projectPath: "", agent: "claude"))

        try index.setCloudProjectPath("/w/beacon", for: id)

        XCTAssertEqual(try index.cloudSessions().first?.projectPath, "/w/beacon")
        XCTAssertEqual(try index.conversationNames()["cse_one"]?.projectPath, "/w/beacon")
        XCTAssertEqual(try index.search(#""matched"*"#, projects: [], limit: 10).first?.projectPath, "/w/beacon")
        // A later listing does not reset it.
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        XCTAssertEqual(try index.conversationNames()["cse_one"]?.projectPath, "/w/beacon")

        try index.setCloudProjectPath(nil, for: id)
        XCTAssertNil(try index.cloudSessions().first?.projectPath)
        XCTAssertEqual(try index.search(#""matched"*"#, projects: [], limit: 10).first?.projectPath, "")
    }

    func testBuilderPruneKeepsCloudSources() async throws {
        let id = CloudSessionID(rawValue: "cse_one")
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        try index.ingestCloudMessages([cloudMessage(1, "survivor")], for: id, lastSequence: 1, textAsOf: t0)
        try ingestLocal("survivor", project: "/w/fd")

        await SearchIndexBuilder(index: index).build([], progress: { _ in })

        XCTAssertEqual(try index.messageCount(forConversation: "cse_one"), 1)
        XCTAssertEqual(try index.messageCount(forConversation: "local1"), 0)
        XCTAssertEqual(try index.search(#""survivor"*"#, projects: [], limit: 10).map(\.conversationID), ["cse_one"])
    }

    /// The cloud join must be a key lookup: as a SCAN it runs over every session for every
    /// FTS match before LIMIT applies (1.6 s against 20 ms at 50k matches × 1,000 sessions).
    func testSearchLooksUpCloudSessionsByKey() throws {
        index = nil
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "EXPLAIN QUERY PLAN " + SQLiteSearchIndex.searchSQL(projectCount: 2)
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var steps: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            steps.append(String(cString: sqlite3_column_text(statement, 3)))
        }
        // A plan step reads "SCAN c …" / "SEARCH c USING …": the second word is the table alias.
        let cloud = steps.filter { ["c", "cloud_session"].contains($0.split(separator: " ").dropFirst().first) }
        XCTAssertFalse(cloud.isEmpty, "no cloud_session step in \(steps)")
        for step in cloud {
            XCTAssertTrue(step.hasPrefix("SEARCH"), "cloud_session is scanned: \(steps)")
        }
    }

    /// A message fetch still in flight when its session is deleted must not leave text that
    /// nothing can delete: prune skips `cloud:` sources and `finishCloudListing` only reaches
    /// ids that have a `cloud_session` row.
    func testIngestAfterDeleteStoresNothing() throws {
        let id = CloudSessionID(rawValue: "cse_gone")
        try index.upsertCloudSessions([summary("cse_gone")], account: "A", listedAt: t0)
        try index.finishCloudListing(account: "A", listed: [])

        try index.ingestCloudMessages([cloudMessage(1, "orphaned")], for: id, lastSequence: 1, textAsOf: t0)

        XCTAssertEqual(try index.messageCount(forConversation: "cse_gone"), 0)
        XCTAssertEqual(try index.search(#""orphaned"*"#, projects: [], limit: 10).count, 0)
        XCTAssertEqual(try index.cloudSessions(), [])
    }

    func testLinksAreOneToMany() throws {
        let id = CloudSessionID(rawValue: "cse_one")
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        let first = CloudLink(
            cloudID: id, localConversationID: UUID(), accountID: "A", checkoutPath: "/w/beacon",
            worktreePath: "/w/beacon-wt/one", teleportedAt: t0
        )
        let second = CloudLink(
            cloudID: id, localConversationID: UUID(), accountID: "B", checkoutPath: "/w/beacon",
            worktreePath: "/w/beacon-wt/two", teleportedAt: t0.addingTimeInterval(60)
        )
        try index.recordCloudLink(second)
        try index.recordCloudLink(first)
        try index.recordCloudLink(first)

        XCTAssertEqual(try index.cloudSessions().first?.links, [first, second])

        // Links outlive the session: they record local conversations.
        try index.finishCloudListing(account: "A", listed: [])
        XCTAssertEqual(try index.cloudSessions(), [])
        try index.upsertCloudSessions([summary("cse_one")], account: "A", listedAt: t0)
        XCTAssertEqual(try index.cloudSessions().first?.links, [first, second])
    }

    /// I2. A local row of a teleported conversation finds its link, after the session is gone too.
    func testCloudLinkForLocalConversation() throws {
        let local = UUID()
        let link = CloudLink(
            cloudID: CloudSessionID(rawValue: "cse_one"), localConversationID: local, accountID: "A",
            checkoutPath: "/w/beacon", worktreePath: "/w/beacon-wt/one", teleportedAt: t0
        )
        try index.recordCloudLink(link)

        XCTAssertEqual(try index.cloudLink(forLocalConversation: local), link)
        XCTAssertNil(try index.cloudLink(forLocalConversation: UUID()))
    }
}
