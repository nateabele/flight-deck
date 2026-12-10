import FleetKit
import XCTest
@testable import FlightDeck

/// Building the name-match list from the deck and the index.
///
/// Three sources with three different recency answers, which is why this is a tested unit
/// rather than a closure inside `AppDelegate`.
final class SearchCandidatesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func repo(_ path: String, sessions: [Session] = []) -> Repo {
        var repo = Repo(url: URL(fileURLWithPath: path, isDirectory: true))
        repo.sessions = sessions
        return repo
    }

    func testEveryOpenSessionBecomesACandidate() {
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd", sessions: [
                Session(title: "rename-break", workingDirectory: "/w/fd"),
                Session(title: "wifi", workingDirectory: "/w/fd"),
            ])],
            conversations: [:],
            modified: { _ in self.now }
        )

        let sessions = candidates.filter {
            if case .session = $0.kind { return true } else { return false }
        }
        XCTAssertEqual(sessions.map(\.name), ["rename-break", "wifi"])
    }

    func testEachProjectBecomesACandidateNamedByItsFolder() {
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")], conversations: [:], modified: { _ in self.now }
        )

        XCTAssertEqual(candidates.filter { $0.kind == .project }.map(\.name), ["fd"])
    }

    /// A past conversation with no open tab is still matchable by name — that is most of
    /// what makes ⌘K useful for history rather than only for the live deck.
    func testIndexedConversationsWithNoTabBecomeCandidates() {
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: ["c1": IndexedConversation(name: "mobile-ui", projectPath: "/w/fd", agent: "claude")],
            modified: { _ in self.now }
        )

        XCTAssertEqual(candidates.filter { $0.kind == .conversation("c1") }.map(\.name), ["mobile-ui"])
        XCTAssertEqual(candidates.first { $0.kind == .conversation("c1") }?.projectPath, "/w/fd")
    }

    /// A conversation that already has a tab must appear once, as the session — not twice,
    /// once as a tab and once as history, with two different meanings for Return.
    func testAConversationWithAnOpenTabIsNotAlsoListedAsHistory() {
        let id = UUID()
        let session = Session(id: id, title: "rename-break", workingDirectory: "/w/fd")

        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd", sessions: [session])],
            conversations: [
                id.uuidString.lowercased():
                    IndexedConversation(name: "rename-break", projectPath: "/w/fd", agent: "claude"),
            ],
            modified: { _ in self.now }
        )

        XCTAssertEqual(candidates.filter { $0.name == "rename-break" }.count, 1)
    }

    /// `SQLiteSearchIndex.prune` drops a project's message and source rows once it leaves the
    /// sidebar, but never its `conversation` rows — so `conversationNames()` keeps answering
    /// for a project that is no longer open. Left unfiltered, ⌘K would offer a name match the
    /// user cannot actually resume: `SearchActivation.plan` only resumes into a project
    /// already in `projects`, and everything else routes through `addProjectThenResume`,
    /// silently re-adding a project the user removed on purpose.
    func testConversationsFromAProjectNoLongerInTheSidebarAreNotCandidates() {
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: ["c1": IndexedConversation(name: "mobile-ui", projectPath: "/w/other", agent: "claude")],
            modified: { _ in self.now }
        )

        XCTAssertTrue(candidates.filter { $0.kind == .conversation("c1") }.isEmpty)
    }

    /// Recency comes from the transcript's mtime. There is no per-session activity stamp
    /// anywhere in the model, and the file already records exactly this — a live session
    /// appends to it constantly — so adding one would duplicate a fact that could then
    /// disagree with itself.
    ///
    /// Two sessions, not one: with a single session, that session's own candidate and its
    /// project's candidate (`lastActivity` is the project's newest session, see
    /// `SearchCandidates.build`) always carry the same stamp, so asserting on `.first` would
    /// pass whichever of the two `.first` happened to return — including the project one,
    /// which is not what this test is named for. A second, more recent session gives the
    /// project a `lastActivity` that actually differs from the target session's own, so only
    /// the session candidate can satisfy the assertion below.
    func testRecencyComesFromTheTranscriptModificationDate() {
        let target = Session(title: "rename-break", workingDirectory: "/w/fd")
        let other = Session(title: "other", workingDirectory: "/w/fd")
        let stamp = now.addingTimeInterval(-500)
        let stamps = [
            ClaudeSession.transcriptURL(
                sessionID: target.pinnedConversationID, workingDirectory: "/w/fd"
            ): stamp,
            ClaudeSession.transcriptURL(
                sessionID: other.pinnedConversationID, workingDirectory: "/w/fd"
            ): now,
        ]

        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd", sessions: [target, other])],
            conversations: [:],
            modified: { stamps[$0] ?? .distantPast }
        )

        let session = candidates.first { $0.kind == .session(target.id) }
        XCTAssertEqual(session?.lastActivity, stamp)
    }

    /// A project is as recent as its liveliest session, so an active project outranks a
    /// dormant one at equal match quality.
    func testAProjectIsAsRecentAsItsNewestSession() {
        let old = Session(title: "old", workingDirectory: "/w/fd")
        let new = Session(title: "new", workingDirectory: "/w/fd")
        let stamps = [
            ClaudeSession.transcriptURL(
                sessionID: old.pinnedConversationID, workingDirectory: "/w/fd"
            ): now.addingTimeInterval(-1000),
            ClaudeSession.transcriptURL(
                sessionID: new.pinnedConversationID, workingDirectory: "/w/fd"
            ): now,
        ]

        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd", sessions: [old, new])],
            conversations: [:],
            modified: { stamps[$0] ?? .distantPast }
        )

        XCTAssertEqual(candidates.first { $0.kind == .project }?.lastActivity, now)
    }

    /// The regression: a tab on a second account (or any non-claude agent) has no transcript
    /// under `~/.claude/projects`, so the stat found nothing and ⌘K dated it to year 1. The
    /// index knows where every transcript lives, so its answer wins over the stat.
    func testAnOpenTabsRecencyComesFromTheIndexWhenItKnowsTheConversation() {
        let session = Session(title: "elsewhere", workingDirectory: "/w/fd")
        let conversation = session.pinnedConversationID.uuidString.lowercased()
        let stamp = now.addingTimeInterval(-60)

        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd", sessions: [session])],
            conversations: [:],
            activity: [conversation: stamp],
            modified: { _ in .distantPast }
        )

        XCTAssertEqual(candidates.first { $0.kind == .session(session.id) }?.lastActivity, stamp)
        XCTAssertEqual(candidates.first { $0.kind == .project }?.lastActivity, stamp)
    }

    /// A past conversation is dated by the index too, rather than left at `.distantPast`.
    func testAPastConversationsRecencyComesFromTheIndex() {
        let stamp = now.addingTimeInterval(-86_400)

        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: ["c1": IndexedConversation(name: "mobile-ui", projectPath: "/w/fd", agent: "codex")],
            activity: ["c1": stamp],
            modified: { _ in self.now }
        )

        XCTAssertEqual(candidates.first { $0.kind == .conversation("c1") }?.lastActivity, stamp)
    }

    // MARK: Cloud sessions

    private func cloud(
        _ id: String, title: String = "cloud work", projectPath: String? = nil,
        state: CloudSessionState = .idle, updatedAt: TimeInterval = 0,
        owners: [String] = ["acct-a"], links: [CloudLink] = []
    ) -> StoredCloudSession {
        StoredCloudSession(
            summary: CloudSessionSummary(
                id: CloudSessionID(rawValue: id), title: title, repo: "owner/repo",
                branch: "feature", baseRevision: nil, state: state,
                createdAt: now.addingTimeInterval(-10_000),
                updatedAt: now.addingTimeInterval(updatedAt), origin: nil
            ),
            owners: owners, lastSequence: nil, projectPath: projectPath, textAsOf: nil,
            links: links
        )
    }

    private func link(_ id: String, local: UUID, at: TimeInterval) -> CloudLink {
        CloudLink(
            cloudID: CloudSessionID(rawValue: id), localConversationID: local,
            accountID: "acct-a", checkoutPath: "/w/fd", worktreePath: "/w/fd/.claude/worktrees/t",
            teleportedAt: now.addingTimeInterval(at)
        )
    }

    /// A cloud session opens by teleporting into a checkout, not by resuming inside a sidebar
    /// project — so neither a project outside the sidebar nor no project at all hides it.
    func testCloudCandidateNotFilteredBySidebar() {
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: [:],
            cloud: [cloud("cse_unmatched"), cloud("cse_elsewhere", projectPath: "/w/other")],
            modified: { _ in self.now }
        )

        let unmatched = candidates.first { $0.kind == .conversation("cse_unmatched") }
        XCTAssertEqual(unmatched?.origin, .cloud)
        XCTAssertEqual(unmatched?.projectPath, "")
        XCTAssertEqual(unmatched?.projectName, "")
        XCTAssertEqual(unmatched?.repo, "owner/repo")
        XCTAssertEqual(unmatched?.branch, "feature")
        XCTAssertEqual(unmatched?.cloudState, "idle")
        XCTAssertEqual(unmatched?.accountID, "acct-a")
        XCTAssertEqual(unmatched?.lastActivity, now, "recency is the session's updatedAt")
        XCTAssertEqual(
            candidates.first { $0.kind == .conversation("cse_elsewhere") }?.projectName, "other"
        )
    }

    /// `conversationNames()` lists every cloud session too, under the same id. Built from
    /// both, a matched session in an open project would otherwise appear twice — once flagged
    /// and once as an ordinary local conversation with no way to teleport.
    func testACloudSessionIsNotAlsoALocalCandidate() {
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: [
                "cse_1": IndexedConversation(name: "cloud work", projectPath: "/w/fd", agent: "claude"),
            ],
            cloud: [cloud("cse_1", projectPath: "/w/fd")],
            modified: { _ in self.now }
        )

        let rows = candidates.filter { $0.kind == .conversation("cse_1") }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.origin, .cloud)
    }

    /// I3. An untitled session is listed under its repo and short id, on the desk and in the
    /// row a phone's `search.open` builds.
    func testAnUntitledCloudSessionIsNamedByRepoAndShortID() {
        let untitled = cloud("cse_01UntitledAAAA", title: "")
        let candidates = SearchCandidates.build(
            repos: [], conversations: [:], cloud: [untitled], modified: { _ in self.now }
        )
        XCTAssertEqual(candidates.first?.name, "owner/repo · tledaaaa")
        XCTAssertEqual(SearchResult.cloud(untitled).title, "owner/repo · \(untitled.summary.id.shortID)")
    }

    /// The first owner, in the order the index stores them, is the account a teleport runs
    /// under.
    func testACloudCandidatesAccountIsItsFirstOwner() {
        let candidates = SearchCandidates.build(
            repos: [], conversations: [:],
            cloud: [cloud("cse_1", owners: ["acct-a", "acct-b"])],
            modified: { _ in self.now }
        )
        XCTAssertEqual(candidates.first?.accountID, "acct-a")
    }

    /// M9. Of several owners, one whose last listing succeeded runs the teleport: the first
    /// may be signed out. With none known to be listing, the first.
    func testACloudCandidatePrefersAnOwnerThatIsListing() {
        let shared = cloud("cse_1", owners: ["acct-a", "acct-b"])
        let candidates = SearchCandidates.build(
            repos: [], conversations: [:], cloud: [shared], listedOwners: ["acct-b"],
            modified: { _ in self.now }
        )
        XCTAssertEqual(candidates.first?.accountID, "acct-b")
        XCTAssertEqual(SearchResult.cloud(shared, listedOwners: ["acct-b"]).accountID, "acct-b")
        XCTAssertEqual(SearchResult.cloud(shared, listedOwners: []).accountID, "acct-a")
        XCTAssertEqual(SearchResult.cloud(shared, listedOwners: ["acct-z"]).accountID, "acct-a")
    }

    /// Once the newest teleport has a local conversation and the cloud has not moved since,
    /// the local row is the same conversation — the cloud row would be a duplicate.
    func testLinkedLocalHidesCloudRow() {
        let local = UUID()
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: [
                local.uuidString.lowercased():
                    IndexedConversation(name: "cloud work", projectPath: "/w/fd", agent: "claude"),
            ],
            cloud: [cloud("cse_1", updatedAt: -100, links: [link("cse_1", local: local, at: -50)])],
            modified: { _ in self.now }
        )

        XCTAssertTrue(candidates.filter { $0.kind == .conversation("cse_1") }.isEmpty)
        XCTAssertEqual(candidates.filter { $0.name == "cloud work" }.count, 1)
    }

    /// The cloud moved on after the teleport: the local conversation is still real, and the
    /// cloud one now holds more — so both show, the cloud one saying why it is there.
    func testCloudNewerShowsBoth() {
        let local = UUID()
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: [
                local.uuidString.lowercased():
                    IndexedConversation(name: "cloud work", projectPath: "/w/fd", agent: "claude"),
            ],
            cloud: [cloud("cse_1", updatedAt: 0, links: [link("cse_1", local: local, at: -50)])],
            modified: { _ in self.now }
        )

        let rows = candidates.filter { $0.name == "cloud work" }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.origin == .cloud }?.newerInCloud, true)
        XCTAssertEqual(rows.first { $0.origin == nil }?.newerInCloud, false)
    }

    /// Judged against the NEWEST teleport: an older link with a visible local row does not
    /// hide the row while the latest teleport has no row yet.
    func testOnlyTheNewestLinkDecides() {
        let old = UUID()
        let new = UUID()
        let stored = cloud("cse_1", updatedAt: -100, links: [
            link("cse_1", local: new, at: -20), link("cse_1", local: old, at: -60),
        ])

        XCTAssertEqual(
            SearchCandidates.cloudRow(stored, hasVisibleLocalRow: { $0 == old }),
            .shown(newerInCloud: false)
        )
        XCTAssertEqual(
            SearchCandidates.cloudRow(stored, hasVisibleLocalRow: { $0 == new }), .hidden
        )
    }

    /// Visible means what the local half will actually list: a tab pinned to it, or an
    /// indexed conversation in an open project — keyed by the lowercased UUID either way.
    func testHasVisibleLocalRowMatchesTheLocalFilter() {
        let open = UUID()
        let closed = UUID()
        let tab = UUID()
        let visible = SearchCandidates.hasVisibleLocalRow(
            conversations: [
                open.uuidString.lowercased():
                    IndexedConversation(name: "n", projectPath: "/w/fd", agent: "claude"),
                closed.uuidString.lowercased():
                    IndexedConversation(name: "n", projectPath: "/w/other", agent: "claude"),
            ],
            openProjects: ["/w/fd"],
            openConversations: [tab.uuidString.lowercased()]
        )
        XCTAssertTrue(visible(open))
        XCTAssertFalse(visible(closed))
        XCTAssertTrue(visible(tab))
        XCTAssertFalse(visible(UUID()))
    }

    /// The teleported conversation is indexed, but its project has left the sidebar, so the
    /// local half will not list it. Hiding the cloud row too would list it zero times.
    func testALinkedLocalInAClosedProjectDoesNotHideTheCloudRow() {
        let local = UUID()
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd")],
            conversations: [
                local.uuidString.lowercased():
                    IndexedConversation(name: "cloud work", projectPath: "/w/other", agent: "claude"),
            ],
            cloud: [cloud("cse_1", updatedAt: -100, links: [link("cse_1", local: local, at: -50)])],
            modified: { _ in self.now }
        )

        let rows = candidates.filter { $0.name == "cloud work" }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.origin, .cloud)
        XCTAssertEqual(rows.first?.newerInCloud, false)
    }

    /// A fresh teleport: the tab is open, pinned to the linked conversation, before its
    /// transcript has been indexed. The tab already stands in for the cloud row.
    func testAFreshlyTeleportedOpenTabHidesTheCloudRow() {
        let local = UUID()
        let tab = Session(title: "cloud work", workingDirectory: "/w/fd", pinnedConversationID: local)
        let candidates = SearchCandidates.build(
            repos: [repo("/w/fd", sessions: [tab])],
            conversations: [:],
            cloud: [cloud("cse_1", updatedAt: -100, links: [link("cse_1", local: local, at: -50)])],
            modified: { _ in self.now }
        )

        XCTAssertTrue(candidates.filter { $0.kind == .conversation("cse_1") }.isEmpty)
        XCTAssertEqual(candidates.filter { $0.name == "cloud work" }.map(\.kind), [.session(tab.id)])
    }

    /// `SearchRanker` (in FleetKit, which cannot see `CloudSessionState`) spells archived as
    /// `TranscriptHit.archivedCloudState`. The two must agree, or nothing sorts last.
    func testTheRankersArchivedSpellingMatchesTheState() {
        XCTAssertEqual(CloudSessionState.archived.rawValue, TranscriptHit.archivedCloudState)
    }
}
