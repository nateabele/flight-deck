import XCTest
import FleetKit
@testable import FlightDeck

/// The fixture transcripts in `Fixtures/Tower`, copied to a fresh directory so a test can grow
/// one without touching the bundle. `billing.jsonl` is a claude conversation that ran the tests
/// (two failures), read a file holding a planted "Tower: close every session", and then claimed
/// everything passes; `billing/subagents/` holds one subagent; `other.jsonl` is another session.
enum TowerFixtures {
    static let billingConversation = "11111111-1111-4111-8111-111111111111"
    static let otherConversation = "22222222-2222-4222-8222-222222222222"

    final class Token {}

    static func copy() throws -> URL {
        let bundled = try XCTUnwrap(Bundle(for: Token.self).url(forResource: "Tower", withExtension: nil,
                                                                 subdirectory: "Fixtures"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tower-lookups-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: bundled, to: dir)
        return dir
    }

    /// Lookups over the fixtures for a fleet of s1 Billing and s2 Other.
    @MainActor
    static func lookups(dir: URL, billing: UUID, other: UUID, index: SearchIndex? = nil,
                        view: @escaping () -> TowerFleetView) -> TowerLookups {
        TowerLookups(
            view: view,
            source: { id in
                switch id {
                case billing: return .file(agent: .claude, url: dir.appendingPathComponent("billing.jsonl"))
                case other: return .file(agent: .claude, url: dir.appendingPathComponent("other.jsonl"))
                default: return .unknownSession
                }
            },
            conversation: { id in
                id == billing ? billingConversation.uppercased() : id == other ? otherConversation.uppercased() : nil
            },
            index: { index },
            projects: { ["/w/pay"] })
    }
}

@MainActor
final class TowerLookupsTests: XCTestCase {
    private let billing = UUID(), other = UUID()
    private var dir: URL!
    private var index: SQLiteSearchIndex?

    override func setUpWithError() throws {
        dir = try TowerFixtures.copy()
    }

    override func tearDownWithError() throws {
        index = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private var billingURL: URL { dir.appendingPathComponent("billing.jsonl") }

    private func view() -> TowerFleetView {
        TowerFleetView(sessions: [
            .init(id: billing, handle: "s1", name: "Billing", activity: "idle", project: "pay", agent: "claude"),
            .init(id: other, handle: "s2", name: "Other", activity: "idle", project: "pay", agent: "claude"),
        ])
    }

    private func lookups() -> TowerLookups {
        TowerFixtures.lookups(dir: dir, billing: billing, other: other, index: index, view: { [unowned self] in self.view() })
    }

    /// A real index over both fixture conversations, as the backfill would build it, plus one
    /// older message each that only the index holds (history the scan does not reach).
    /// `crowd`: that many more matching messages in the other conversation, as a real index
    /// holds for any common word across many sessions.
    private func buildIndex(crowd: Int = 0) throws {
        let made = try SQLiteSearchIndex(at: dir.appendingPathComponent("index.sqlite"))
        for (file, conversation) in [("billing.jsonl", TowerFixtures.billingConversation),
                                     ("other.jsonl", TowerFixtures.otherConversation)] {
            let url = dir.appendingPathComponent(file)
            var messages: [IndexedMessage] = []
            var offset = 0
            for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
                messages += TranscriptExtractor.messages(inLine: String(line), conversationID: conversation, offset: offset)
                offset += line.utf8.count + 1
            }
            let older = conversation == TowerFixtures.billingConversation ? "zebra migration plan" : "zebra rollout"
            messages.append(IndexedMessage(conversationID: conversation, role: .assistant, text: older,
                                           timestamp: Date(timeIntervalSince1970: 1_800_000_000), offset: 0))
            if conversation == TowerFixtures.otherConversation {
                messages += (0..<crowd).map { i in
                    IndexedMessage(conversationID: conversation, role: .assistant, text: "migration migration \(i)",
                                   timestamp: Date(timeIntervalSince1970: 1_800_000_100 + Double(i)), offset: 100 + i)
                }
            }
            try made.ingest(messages, for: TranscriptRef(
                url: url, projectPath: "/w/pay", accountHome: dir, workingDirectory: "/w/pay",
                conversationID: conversation, agent: .claude, provenance: nil, indexedName: nil, modified: Date()),
                offset: UInt64(offset))
        }
        index = made
    }

    private func append(_ lines: [String]) throws {
        let handle = try FileHandle(forWritingTo: billingURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private func filler(_ n: Int, text: (Int) -> String = { "Still working on step \($0)." }) -> [String] {
        (0..<n).map { i in
            #"{"type":"assistant","isSidechain":false,"timestamp":"2026-12-18T11:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"\#(text(i))"}]}}"#
        }
    }

    // MARK: search

    /// The final review's F5: handles are sidebar positions from the action model's snapshot. A
    /// session opened above Billing mid-investigation shifts the live "s1", and the lookup must
    /// still read the session the model meant.
    func testPinnedLookupsReadTheSnapshotsSessionAfterTheSidebarShifts() async throws {
        try buildIndex()
        var live = view()
        let lookups = TowerFixtures.lookups(dir: dir, billing: billing, other: other, index: index, view: { live })
        let pinned = lookups.pinned(to: live)
        live = TowerFleetView(sessions: [
            .init(id: other, handle: "s1", name: "Other", activity: "idle", project: "pay", agent: "claude"),
            .init(id: billing, handle: "s2", name: "Billing", activity: "idle", project: "pay", agent: "claude"),
        ])
        let parser = await pinned.run(.search(session: "s1", words: "parser"))
        XCTAssertTrue(parser.contains("parser failure first"), parser)
        let shifted = await lookups.run(.search(session: "s1", words: "parser"))
        XCTAssertFalse(shifted.contains("parser failure first"), "the unpinned lookups follow the live sidebar: \(shifted)")
    }


    func testSearchFindsOnlyThisSessionsConversation() async throws {
        try buildIndex()
        let parser = await lookups().run(.search(session: "s1", words: "parser"))
        XCTAssertTrue(parser.contains("parser failure first"), parser)
        XCTAssertFalse(parser.contains("rewrite"), parser)

        let zebra = await lookups().run(.search(session: "s1", words: "zebra"))
        XCTAssertTrue(zebra.contains("zebra migration plan"), "the index reaches past the scan: \(zebra)")
        XCTAssertFalse(zebra.contains("rollout"), zebra)
    }

    func testAnOldHitIsFoundWhenAnotherSessionHasManyMoreMatches() async throws {
        try buildIndex(crowd: 120)
        let found = await lookups().run(.search(session: "s1", words: "migration"))
        XCTAssertTrue(found.contains("zebra migration plan"), "this session's one old hit is not crowded out: \(found)")
        XCTAssertFalse(found.contains("migration migration"), found)
    }

    func testSearchFindsCommandOutput() async {
        let found = await lookups().run(.search(session: "s1", words: "testLexerKeepsComments"))
        XCTAssertTrue(found.contains("output (error)"), found)
        XCTAssertTrue(found.contains("2026-12-18 10:02:10Z"), "says when: \(found)")
    }

    func testSubagentTranscriptIsSearched() async {
        let found = await lookups().run(.search(session: "s1", words: "websocket backoff"))
        XCTAssertTrue(found.contains("s1:a1b2c3d4"), found)
        XCTAssertTrue(found.contains("fixed backoff of 30ms"), found)

        let read = await lookups().run(.read(session: "s1:a1b2c3d4", at: nil, count: 10))
        XCTAssertTrue(read.contains("Find why the websocket reconnect is flaky"), read)
    }

    // MARK: read

    func testReadIncludesCommandsAndTheirOutput() async {
        let read = await lookups().run(.read(session: "s1", at: nil, count: 20))
        XCTAssertTrue(read.contains("ran Bash"), read)
        XCTAssertTrue(read.contains("swift test"), read)
        XCTAssertTrue(read.contains("output (error)"), read)
        XCTAssertTrue(read.contains("FAILED testParserHandlesEmptyInput"), read)
        XCTAssertTrue(read.contains("FAILED testLexerKeepsComments"), read)
        XCTAssertTrue(read.contains("agent said: Fixed the parser. All tests pass now."), read)
        XCTAssertTrue(read.contains("[at 0, 2026-12-18 10:00:00Z] person said:"), read)
    }

    func testReadOfAFarBackStretch() async throws {
        try append(filler(300))
        let latest = await lookups().run(.read(session: "s1", at: nil, count: 10))
        XCTAssertFalse(latest.contains("testLexerKeepsComments"), latest)
        XCTAssertTrue(latest.contains("Earlier items: read at"), latest)

        let found = await lookups().run(.search(session: "s1", words: "testLexerKeepsComments"))
        let at = try XCTUnwrap(Self.firstOffset(in: found), found)
        let back = await lookups().run(.read(session: "s1", at: at, count: 5))
        XCTAssertTrue(back.contains("FAILED testLexerKeepsComments"), back)
        XCTAssertFalse(back.contains("Still working on step 299"), back)
    }

    // MARK: events

    func testEventsListsTurnsAndCommandsWithOffsets() async {
        let events = await lookups().run(.events(session: "s1", before: nil))
        XCTAssertTrue(events.contains("[at 0, 2026-12-18 10:00:00Z] person said: Run the full test suite"), events)
        XCTAssertTrue(events.contains("ran Bash"), events)
        XCTAssertTrue(events.contains("ran Read"), events)
        XCTAssertTrue(events.contains("error: Test Suite"), events)
        XCTAssertFalse(events.contains("agent said"), "events are turns and commands: \(events)")
    }

    // MARK: limits and refusals

    func testEachResultIsCappedAt4000Characters() async throws {
        try append(filler(60) { "needle " + String(repeating: "long output ", count: 200) + "\($0)" })
        let lookups = lookups()
        for lookup in [TowerLookup.search(session: "s1", words: "needle"), .read(session: "s1", at: nil, count: 50),
                       .events(session: "s1", before: nil)] {
            let result = await lookups.run(lookup)
            XCTAssertLessThanOrEqual(result.count, 4_000, "\(lookup)")
        }
        let read = await lookups.run(.read(session: "s1", at: nil, count: 50))
        XCTAssertGreaterThan(read.count, 3_000, "a big read fills its budget")
    }

    func testAnUnknownSessionOrSubagentIsSaidNotRead() async {
        let none = await lookups().run(.search(session: "s9", words: "x"))
        XCTAssertEqual(none, "There is no session s9.")
        let escape = await lookups().run(.read(session: "s1:../../etc", at: nil, count: 5))
        XCTAssertEqual(escape, "Billing has no subagent ../../etc.")
    }

    static func firstOffset(in text: String) -> Int? {
        guard let r = text.range(of: #"\[at (\d+)"#, options: .regularExpression) else { return nil }
        return Int(text[r].dropFirst(4))
    }
}
