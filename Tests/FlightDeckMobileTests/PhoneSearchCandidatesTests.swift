import FleetKit
import XCTest
@testable import FlightDeckMobile

final class PhoneSearchCandidatesTests: XCTestCase {
    /// A conversation with a live tab is contributed by the tab and not again by the
    /// catalogue — otherwise it appears twice with two different meanings for a tap.
    func testALiveSessionClaimsItsConversation() {
        let id = UUID()
        let projects = [WireProject(
            id: UUID(), name: "flight-deck", path: "/proj",
            sessions: [WireSession(id: id, title: "rename fix", agent: "claude")]
        )]
        let catalogue = WireConversationCatalogue(
            conversations: [WireConversation(
                id: id.uuidString.lowercased(), name: "rename fix", projectPath: "/proj"
            )],
            sessionActivity: [:]
        )

        let candidates = PhoneSearchCandidates.build(
            projects: projects, catalogue: catalogue
        )

        XCTAssertEqual(candidates.filter { $0.name == "rename fix" }.count, 1)
    }

    /// A catalogue entry for a project the phone is not showing is dropped: tapping it
    /// would ask the Mac to re-add a project the user removed.
    func testCatalogueEntriesOutsideTheFleetAreDropped() {
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(id: UUID(), name: "a", path: "/a")],
            catalogue: WireConversationCatalogue(
                conversations: [WireConversation(id: "x", name: "gone", projectPath: "/b")],
                sessionActivity: [:]
            )
        )
        XCTAssertFalse(candidates.contains { $0.name == "gone" })
    }

    /// No entry in `sessionActivity` sorts last within its tier rather than crashing or
    /// sorting first.
    func testAbsentSessionActivityBecomesDistantPast() {
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(
                id: UUID(), name: "a", path: "/a",
                sessions: [WireSession(id: UUID(), title: "t", agent: "claude")]
            )],
            catalogue: WireConversationCatalogue(conversations: [], sessionActivity: [:])
        )
        XCTAssertEqual(candidates.first { $0.name == "t" }?.lastActivity, .distantPast)
    }

    /// A session present in `sessionActivity` carries that transcript's mtime, not
    /// `.distantPast` — this is the whole reason recency rides the catalogue reply rather
    /// than a `WireSession` field.
    func testPresentSessionActivityIsUsedAsIs() {
        let id = UUID()
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(
                id: UUID(), name: "a", path: "/a",
                sessions: [WireSession(id: id, title: "t", agent: "claude")]
            )],
            catalogue: WireConversationCatalogue(
                conversations: [], sessionActivity: [id.uuidString: stamp]
            )
        )
        XCTAssertEqual(candidates.first { $0.name == "t" }?.lastActivity, stamp)
    }

    /// The whole reason this function takes a catalogue: an unclaimed conversation for an
    /// open project must actually surface, as a `.conversation` candidate carrying the
    /// conversation id, a project name derived from the path (not the raw path itself), and
    /// `.distantPast` recency. If the append loop were deleted, or its `where` clause
    /// inverted, this conversation would never appear and this assertion would fail.
    func testAnUnclaimedConversationInAnOpenProjectAppearsAsAConversationCandidate() {
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(id: UUID(), name: "flight-deck", path: "/proj")],
            catalogue: WireConversationCatalogue(
                conversations: [WireConversation(
                    id: "abc123", name: "old chat", projectPath: "/proj"
                )],
                sessionActivity: [:]
            )
        )

        let candidate = candidates.first { $0.name == "old chat" }
        XCTAssertEqual(candidate?.kind, .conversation("abc123"))
        XCTAssertEqual(candidate?.projectName, "proj")
        XCTAssertEqual(candidate?.lastActivity, .distantPast)
    }

    /// A codex conversation matched by name must carry codex's agent through to the
    /// candidate, not the `NameCandidate` default of "claude" — otherwise the row draws
    /// claude's glyph on a codex conversation, while the same conversation matched by
    /// transcript content (which carries `TranscriptHit.agent`) draws codex's, leaving two
    /// rows that contradict each other about what wrote the conversation.
    func testAConversationCandidateCarriesTheCatalogueEntrysAgent() {
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(id: UUID(), name: "flight-deck", path: "/proj")],
            catalogue: WireConversationCatalogue(
                conversations: [WireConversation(
                    id: "abc123", name: "old chat", projectPath: "/proj", agent: "codex"
                )],
                sessionActivity: [:]
            )
        )

        XCTAssertEqual(candidates.first { $0.name == "old chat" }?.agent, "codex")
    }

    /// A project row carries its newest session's activity, not its first or its last in
    /// list order — so a project whose fresher session is listed FIRST still sorts as fresh.
    /// The fresher session is deliberately first here: were the implementation to regress
    /// from `max` to "whichever session is processed last wins", this ordering is exactly
    /// what would expose it (a same-order regression would not).
    func testAProjectCandidateCarriesTheNewerOfItsTwoSessionsActivity() {
        let older = UUID()
        let newer = UUID()
        let olderStamp = Date(timeIntervalSince1970: 1_000)
        let newerStamp = Date(timeIntervalSince1970: 2_000)
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(
                id: UUID(), name: "flight-deck", path: "/proj",
                sessions: [
                    WireSession(id: newer, title: "new", agent: "claude"),
                    WireSession(id: older, title: "old", agent: "claude"),
                ]
            )],
            catalogue: WireConversationCatalogue(
                conversations: [],
                sessionActivity: [
                    older.uuidString: olderStamp,
                    newer.uuidString: newerStamp,
                ]
            )
        )

        XCTAssertEqual(
            candidates.first { $0.kind == .project }?.lastActivity, newerStamp
        )
    }

    /// A codex tab's conversation id is its thread id, not its tab id. With the Mac's map the
    /// tab claims its catalogue row — no duplicate — and carries the id the ranker needs to
    /// recognise its transcript hits as an open session's.
    func testATabClaimsTheConversationTheMacSaysItIsPinnedTo() {
        let tab = UUID()
        let thread = "019a0000-0000-7000-8000-000000000001"
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(
                id: UUID(), name: "a", path: "/a",
                sessions: [WireSession(id: tab, title: "codex tab", agent: "codex")]
            )],
            catalogue: WireConversationCatalogue(
                conversations: [WireConversation(
                    id: thread, name: "codex chat", projectPath: "/a", agent: "codex"
                )],
                sessionActivity: [:],
                sessionConversations: [tab.uuidString: thread]
            )
        )

        XCTAssertFalse(candidates.contains { $0.name == "codex chat" })
        XCTAssertEqual(candidates.first { $0.name == "codex tab" }?.conversationID, thread)
    }

    /// An older Mac sends no map. A claude tab's id lowercased IS its conversation id at birth,
    /// so that stays the fallback.
    func testATabFallsBackToItsOwnIDWhenTheMacSendsNoMap() {
        let tab = UUID()
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(
                id: UUID(), name: "a", path: "/a",
                sessions: [WireSession(id: tab, title: "t", agent: "claude")]
            )],
            catalogue: WireConversationCatalogue(conversations: [], sessionActivity: [:])
        )
        XCTAssertEqual(
            candidates.first { $0.name == "t" }?.conversationID, tab.uuidString.lowercased()
        )
    }

    /// A cloud session no Mac checkout matched has no project: it still lists — the fleet
    /// filter exempts cloud entries — carries its own recency and flags, and the row places
    /// it by `repo · branch` where a project name would go.
    func testCloudConversationShowsRepoWhenNoProject() {
        let updated = Date(timeIntervalSince1970: 1_800_000_000)
        let candidates = PhoneSearchCandidates.build(
            projects: [WireProject(id: UUID(), name: "a", path: "/a")],
            catalogue: WireConversationCatalogue(
                conversations: [WireConversation(
                    id: "cse_1", name: "cloud work", projectPath: "", origin: .cloud,
                    repo: "owner/repo", branch: "feature", cloudState: "running",
                    updatedAt: updated
                )],
                sessionActivity: [:]
            )
        )

        let candidate = candidates.first { $0.kind == .conversation("cse_1") }
        XCTAssertEqual(candidate?.origin, .cloud)
        XCTAssertEqual(candidate?.lastActivity, updated)
        XCTAssertEqual(candidate?.projectName, "")

        let row = SearchRanker.rank(names: candidates, query: "cloud", transcripts: [])
            .first { $0.kind == .conversation("cse_1") }
        XCTAssertEqual(row?.isCloud, true)
        XCTAssertEqual(row?.locationLabel, "owner/repo · feature")
    }
}
