import XCTest
import FleetKit
@testable import FlightDeck

/// The order results come back in.
///
/// Two rules, in this order: match quality tiers the list, and within a tier the most
/// recently active thing wins. Scores are never compared across tiers — a BM25 score and a
/// fuzzy-subsequence score are not on the same scale.
final class SearchRankerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }

    private func session(
        _ name: String, project: String = "flight-deck", activity: TimeInterval,
        conversation: String? = nil, tab: UUID = UUID()
    ) -> NameCandidate {
        NameCandidate(
            id: name, kind: .session(tab), name: name,
            projectPath: "/w/\(project)", projectName: project,
            lastActivity: ago(activity), conversationID: conversation
        )
    }

    /// A past conversation with no tab — what `SearchCandidates` contributes from the index.
    private func closed(_ name: String) -> NameCandidate {
        NameCandidate(
            id: "conversation:\(name)", kind: .conversation(name), name: name,
            projectPath: "/w/flight-deck", projectName: "flight-deck",
            lastActivity: .distantPast, conversationID: name
        )
    }

    /// Wraps a term in the sentinels FTS5's `snippet()` marks matches with.
    private func marked(_ term: String) -> String {
        "\(SnippetSentinel.open)\(term)\(SnippetSentinel.close)"
    }

    private func project(_ name: String, activity: TimeInterval) -> NameCandidate {
        NameCandidate(
            id: "project-\(name)", kind: .project, name: name,
            projectPath: "/w/\(name)", projectName: name,
            lastActivity: ago(activity), conversationID: nil
        )
    }

    private func hit(
        _ conversation: String, snippet: String, activity: TimeInterval, rowID: Int64 = 1,
        provenance: String? = nil, agent: String = "claude", workingDirectory: String = "",
        transcriptPath: String = ""
    ) -> TranscriptHit {
        TranscriptHit(
            rowID: rowID, conversationID: conversation, projectPath: "/w/flight-deck",
            conversationName: conversation, snippet: snippet, timestamp: ago(activity), offset: 0,
            agent: agent, provenance: provenance, workingDirectory: workingDirectory,
            transcriptPath: transcriptPath
        )
    }

    /// The headline rule. An exact match that is weeks old still beats a fuzzy match from a
    /// minute ago, because quality tiers the list before recency touches it.
    func testTierBeatsRecency() {
        let results = SearchRanker.rank(
            names: [
                session("re-name-me", activity: 60),       // fuzzy, one minute old
                session("rename", activity: 60 * 60 * 24 * 30), // exact, a month old
            ],
            query: "rename",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.title), ["rename", "re-name-me"])
    }

    /// The rule the user chose: within one tier, the thing touched most recently wins.
    func testRecencyOrdersWithinATier() {
        let results = SearchRanker.rank(
            names: [
                session("rename-old", activity: 60 * 60 * 24),
                session("rename-new", activity: 60),
            ],
            query: "rename",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.title), ["rename-new", "rename-old"])
    }

    /// "Prioritizes session and project names" is a hard rule, not a nudge: no transcript
    /// hit, however fresh or however well it matches, may outrank any name match.
    func testNoTranscriptHitOutranksAnyNameMatch() {
        let results = SearchRanker.rank(
            names: [session("re-name-me", activity: 60 * 60 * 24 * 365)],  // fuzzy, a year old
            query: "rename",
            transcripts: [hit("mobile-ui", snippet: "the rename bug", activity: 1)]
        )

        XCTAssertEqual(results.first?.title, "re-name-me")
        XCTAssertEqual(results.last?.kind, .conversation("mobile-ui"))
    }

    /// Sessions before projects at equal tier: the deck is session-centric and activating a
    /// result opens a session, so a session is the more likely intent.
    func testSessionsRankAboveProjectsAtTheSameTier() {
        let results = SearchRanker.rank(
            names: [
                project("rename", activity: 1),          // more recent
                session("rename", activity: 60 * 60),
            ],
            query: "rename",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.kind), [.session(results[0].kindSessionID!), .project])
    }

    /// Transcript hits carry the FTS5 snippet; name matches carry highlight ranges. The row
    /// draws one or the other, so a result must never arrive with neither.
    func testTranscriptHitsCarryASnippetAndNameMatchesCarryRanges() {
        let results = SearchRanker.rank(
            names: [session("rename-break", activity: 1)],
            query: "rename",
            transcripts: [hit("mobile-ui", snippet: "don't fire a rename", activity: 2)]
        )

        XCTAssertNil(results[0].snippet)
        XCTAssertFalse(results[0].highlightedRanges.isEmpty)
        XCTAssertEqual(results[1].snippet, "don't fire a rename")
        XCTAssertTrue(results[1].highlightedRanges.isEmpty)
    }

    /// A conversation with many matching messages contributes a short, adjacent group — not a
    /// row per match, which read as the same session listed over and over.
    func testAConversationsMatchesAreCappedAndGroupedTogether() {
        let results = SearchRanker.rank(
            names: [],
            query: "rename",
            transcripts: [
                // `activity` counts backwards — it is seconds ago — so mobile-ui's leading hit
                // is the more recent of the two conversations and its group sorts first.
                hit("mobile-ui", snippet: "best", activity: 1),
                hit("mobile-ui", snippet: "second", activity: 2),
                hit("mobile-ui", snippet: "third", activity: 3),
                hit("mobile-ui", snippet: "dropped", activity: 4),
                hit("tailscale", snippet: "elsewhere", activity: 9),
            ]
        )

        XCTAssertEqual(results.count, SearchRanker.maxMatchesPerConversation + 1)
        // Adjacent, and in the order the index returned them (BM25 relevance).
        XCTAssertEqual(results.map(\.title), ["mobile-ui", "mobile-ui", "mobile-ui", "tailscale"])
        XCTAssertEqual(results.map(\.snippet), ["best", "second", "third", "elsewhere"])
        // Only the group leader carries a heading; the rest draw indented and headless.
        XCTAssertEqual(results.map(\.isContinuation), [false, true, true, false])
    }

    /// 86% of rollouts on a working machine are `codex exec` runs, and on the machine this
    /// was measured on 485 of 487 were in ONE repo. Sharing the transcript tier lets that
    /// project's automation bury its conversations.
    func testExecHitsSortBelowEveryInteractiveHit() {
        let results = SearchRanker.rank(
            names: [],
            query: "rename",
            transcripts: [
                // The exec hit is the more recent of the two — recency alone would put it
                // first — but automation must still sort last regardless of timestamp.
                hit("ci-runner", snippet: "rename in ci", activity: 1, provenance: "exec"),
                hit("mobile-ui", snippet: "rename bug", activity: 60),
            ]
        )

        XCTAssertEqual(results.map(\.title), ["mobile-ui", "ci-runner"])
        XCTAssertEqual(results.map(\.tier), [.transcript, .automated])
    }

    /// The invariant the two-clock design depends on: transcript results are appended whole,
    /// below the sorted name matches, so a late batch can only append BELOW what is drawn and
    /// cannot shove the highlighted row out from under someone reaching for Return.
    func testAutomatedTierStillAppendsBelowNameMatches() {
        let results = SearchRanker.rank(
            names: [session("re-name-me", activity: 60 * 60 * 24 * 365)],  // fuzzy, a year old
            query: "rename",
            transcripts: [hit("ci-runner", snippet: "the rename bug", activity: 1, provenance: "exec")]
        )

        XCTAssertEqual(results.first?.title, "re-name-me")
        XCTAssertEqual(results.last?.kind, .conversation("ci-runner"))
        XCTAssertEqual(results.last?.tier, .automated)
    }

    /// Grouping must survive the partition — a conversation's continuation rows stay adjacent
    /// to their heading row rather than being split across the tier boundary.
    func testAnExecConversationKeepsItsRowsAdjacent() {
        let results = SearchRanker.rank(
            names: [],
            query: "rename",
            transcripts: [
                // Both exec hits are more recent than either interactive hit, so a partition
                // done row-by-row rather than group-by-group would interleave them.
                hit("ci-runner", snippet: "exec best", activity: 1, provenance: "exec"),
                hit("ci-runner", snippet: "exec second", activity: 2, provenance: "exec"),
                hit("mobile-ui", snippet: "interactive best", activity: 10),
                hit("mobile-ui", snippet: "interactive second", activity: 11),
            ]
        )

        XCTAssertEqual(
            results.map(\.title), ["mobile-ui", "mobile-ui", "ci-runner", "ci-runner"]
        )
        XCTAssertEqual(
            results.map(\.snippet),
            ["interactive best", "interactive second", "exec best", "exec second"]
        )
        XCTAssertEqual(results.map(\.tier), [.transcript, .transcript, .automated, .automated])
        XCTAssertEqual(results.map(\.isContinuation), [false, true, false, true])
    }

    func testNamesThatDoNotMatchAreExcluded() {
        let results = SearchRanker.rank(
            names: [session("wifi", activity: 1), session("rename", activity: 2)],
            query: "rename",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.title), ["rename"])
    }

    /// The empty-query state: every session, most recent first, so ⌘K-Return returns you to
    /// what you were just doing. Projects and transcript hits stay out — an empty query has
    /// nothing for FTS5 to match, and a list of every project is not what that gesture means.
    func testAnEmptyQueryListsSessionsByRecency() {
        let results = SearchRanker.rank(
            names: [
                session("older", activity: 60 * 60),
                project("a-project", activity: 1),
                session("newer", activity: 60),
            ],
            query: "",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.title), ["newer", "older"])
    }

    /// Ordering must be total. Two candidates identical in tier and timestamp would
    /// otherwise sort unstably, and a list that reshuffles between identical keystrokes is
    /// exactly the jitter the panel's stable-selection property is meant to prevent.
    func testOrderingIsDeterministicWhenTierAndRecencyTie() {
        let stamp: TimeInterval = 60
        let first = SearchRanker.rank(
            names: [session("rename-a", activity: stamp), session("rename-b", activity: stamp)],
            query: "rename", transcripts: []
        )
        let second = SearchRanker.rank(
            names: [session("rename-b", activity: stamp), session("rename-a", activity: stamp)],
            query: "rename", transcripts: []
        )

        XCTAssertEqual(first.map(\.title), second.map(\.title))
    }

    /// `TranscriptHit`'s agent, working directory and transcript path must survive the trip
    /// into the `SearchResult` an activator actually reads. `rank()` used to build that row
    /// from the hit's other fields and silently drop these three — an activator reading
    /// `result.agent` saw only the struct's default.
    func testACodexHitCarriesItsAgentAndPathsThroughRank() {
        let results = SearchRanker.rank(
            names: [],
            query: "rename",
            transcripts: [
                hit(
                    "worktree-session", snippet: "renamed the field", activity: 1,
                    agent: "codex",
                    workingDirectory: "/w/flight-deck/.claude/worktrees/rename",
                    transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"
                )
            ]
        )

        XCTAssertEqual(results.map(\.agent), ["codex"])
        XCTAssertEqual(
            results.map(\.workingDirectory), ["/w/flight-deck/.claude/worktrees/rename"]
        )
        XCTAssertEqual(
            results.map(\.transcriptPath),
            ["/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"]
        )
    }

    // MARK: - Open sessions over closed ones, at equal match quality

    /// Name matches: at the same tier the open tab wins, however long ago it was touched.
    func testAnOpenSessionsNameBeatsAClosedConversationsAtTheSameTier() {
        let results = SearchRanker.rank(
            names: [closed("rename"), session("rename", activity: 60 * 60 * 24 * 30)],
            query: "rename",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.id), ["rename", "conversation:rename"])
    }

    /// The case that was reported: "Infra" against a closed "Infra Review" and an open
    /// "On-Premise Infra". Both names contain the word, so the open tab wins.
    func testAnOpenSessionWithTheWordLaterInItsNameBeatsAClosedOneStartingWithIt() {
        let results = SearchRanker.rank(
            names: [closed("Infra Review"), session("On-Premise Infra", activity: 60 * 60)],
            query: "Infra",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.title), ["On-Premise Infra", "Infra Review"])
    }

    /// ...but the preference is only a tiebreak: a closed conversation whose name matches
    /// better still outranks an open tab whose name matches worse.
    func testAClosedConversationsBetterNameStillWins() {
        let results = SearchRanker.rank(
            names: [session("rename-flow", activity: 1), closed("rename")],
            query: "rename",
            transcripts: []
        )

        XCTAssertEqual(results.map(\.id), ["conversation:rename", "rename-flow"])
    }

    /// Transcript hits: both conversations match the same word the same way, so the one with
    /// a tab open wins — even though the closed conversation's hit is newer.
    func testAnOpenSessionsTranscriptHitBeatsAClosedOneMatchingTheSameWords() {
        let results = SearchRanker.rank(
            names: [session("wifi", activity: 60, conversation: "live")],
            query: "rename",
            transcripts: [
                hit("old", snippet: "the \(marked("rename")) bug", activity: 1),
                hit("live", snippet: "the \(marked("rename")) flow", activity: 60 * 60),
            ]
        )

        XCTAssertEqual(results.compactMap(\.snippet).first, "the \(marked("rename")) flow")
    }

    /// A session candidate built without a conversation id — a phone talking to a Mac that
    /// predates `sessionConversations` — falls back to its tab id, which a claude tab starts
    /// pinned to.
    func testASessionWithNoConversationIDIsRecognisedAsOpenByItsTabID() {
        let tab = UUID()
        let results = SearchRanker.rank(
            names: [session("wifi", activity: 60, tab: tab)],
            query: "rename",
            transcripts: [
                hit("old", snippet: "the \(marked("rename")) bug", activity: 1),
                hit(tab.uuidString.lowercased(), snippet: "a \(marked("rename")) flow", activity: 600),
            ]
        )

        XCTAssertEqual(results.compactMap(\.snippet).first, "a \(marked("rename")) flow")
    }

    /// A closed conversation holding the typed words as a phrase beats an open one that only
    /// has them scattered: the open preference never overrides a better textual match.
    func testAClosedConversationWithThePhraseBeatsAnOpenOneWithScatteredWords() {
        let results = SearchRanker.rank(
            names: [session("wifi", activity: 60, conversation: "live")],
            query: "rename flow",
            transcripts: [
                hit("live", snippet: "\(marked("flow")) then a \(marked("rename"))", activity: 1),
                hit("old", snippet: "the \(marked("rename")) \(marked("flow")) broke", activity: 600),
            ]
        )

        XCTAssertEqual(results.map(\.conversationID), ["old", "live"])
    }

    /// The whole word typed beats a longer word it is only the start of — "rename" is a
    /// better match for "rename" than "renamed" is, so the closed conversation wins.
    func testAWholeWordMatchBeatsAPrefixMatchFromAnOpenSession() {
        let results = SearchRanker.rank(
            names: [session("wifi", activity: 60, conversation: "live")],
            query: "rename",
            transcripts: [
                hit("live", snippet: "we \(marked("renamed")) it", activity: 1),
                hit("old", snippet: "please \(marked("rename")) it", activity: 600),
            ]
        )

        XCTAssertEqual(results.map(\.conversationID), ["old", "live"])
    }

    /// Automation stays last even when its conversation has a tab open.
    func testAnOpenExecConversationStillSortsBelowClosedInteractiveHits() {
        let results = SearchRanker.rank(
            names: [session("ci", activity: 1, conversation: "ci-runner")],
            query: "rename",
            transcripts: [
                hit("ci-runner", snippet: "\(marked("rename"))", activity: 1, provenance: "exec"),
                hit("old", snippet: "\(marked("rename"))", activity: 600),
            ]
        )

        XCTAssertEqual(results.map(\.conversationID), ["old", "ci-runner"])
    }

    // MARK: Cloud

    private func cloudName(
        _ name: String, state: String = "idle", activity: TimeInterval = 1,
        accountID: String? = nil, newerInCloud: Bool = false
    ) -> NameCandidate {
        NameCandidate(
            id: "conversation:\(name)", kind: .conversation(name), name: name,
            projectPath: "", projectName: "", lastActivity: ago(activity), conversationID: name,
            origin: .cloud, repo: "owner/repo", branch: "main", cloudState: state,
            accountID: accountID, newerInCloud: newerInCloud
        )
    }

    private func cloudHit(
        _ conversation: String, snippet: String, activity: TimeInterval, state: String
    ) -> TranscriptHit {
        TranscriptHit(
            rowID: 1, conversationID: conversation, projectPath: "",
            conversationName: conversation, snippet: snippet, timestamp: ago(activity), offset: 0,
            origin: .cloud, repo: "owner/repo", branch: "main", cloudState: state
        )
    }

    /// Archived cloud sessions are finished work: still findable, never ahead of anything at
    /// the same match quality — however recent, and whether matched by name or by text. A
    /// better tier still wins, which is what keeps this a tiebreak and not a demotion.
    func testArchivedCloudSortsLastWithinTier() {
        let results = SearchRanker.rank(
            names: [
                cloudName("rename archived", state: "archived", activity: 1),
                closed("rename closed"),
                cloudName("rename live", state: "idle", activity: 60),
                cloudName("rename", state: "archived", activity: 1),  // exact: a better tier
                // The text hit's own session: a candidate, or its text would be dropped.
                cloudName("archived-text", state: "archived"),
            ],
            query: "rename",
            transcripts: [
                cloudHit("archived-text", snippet: marked("rename"), activity: 1, state: "archived"),
                hit("local-text", snippet: marked("rename"), activity: 600),
            ]
        )

        XCTAssertEqual(results.map(\.title), [
            "rename", "rename live", "rename closed", "rename archived",
            "local-text", "archived-text",
        ])
        XCTAssertTrue(results.last?.isArchivedCloud ?? false)
    }

    /// The cloud fields reach the row from both halves, and a cloud session no checkout
    /// matched is placed by `repo · branch`, never by a folder name made up from "".
    func testCloudFieldsCarryThroughRank() {
        let results = SearchRanker.rank(
            names: [cloudName("rename live", state: "running", activity: 1), cloudName("text")],
            query: "rename",
            transcripts: [cloudHit("text", snippet: marked("rename"), activity: 1, state: "needsInput")]
        )

        XCTAssertEqual(results.map(\.origin), [.cloud, .cloud])
        XCTAssertEqual(results.map(\.cloudState), ["running", "needsInput"])
        XCTAssertEqual(results.map(\.projectName), ["", ""])
        XCTAssertEqual(results.map(\.locationLabel), ["owner/repo · main", "owner/repo · main"])
    }

    /// A cloud session hidden behind its local copy is in no candidate list, so its mirrored
    /// text must not list the conversation a second time beside the local one's hits.
    func testAHiddenCloudSessionsTextDoesNotFormAGroup() {
        let results = SearchRanker.rank(
            names: [closed("x")],
            query: "rename",
            transcripts: [
                hit("x", snippet: marked("rename"), activity: 60),
                cloudHit("cse_hidden", snippet: marked("rename"), activity: 1, state: "idle"),
            ]
        )

        XCTAssertEqual(results.map(\.conversationID), ["x"])
    }

    /// When the desk could not read its cloud sessions, a matched one still arrives through
    /// `conversationNames()` as an ordinary candidate. Its id is known, so its text stays —
    /// degraded to a local-looking name row, but not lost.
    func testACloudHitWhoseIDIsOnlyALocalCandidateStillShows() {
        let results = SearchRanker.rank(
            names: [closed("cse_1")],
            query: "rename",
            transcripts: [cloudHit("cse_1", snippet: marked("rename"), activity: 1, state: "idle")]
        )

        XCTAssertEqual(results.map(\.conversationID), ["cse_1"])
        XCTAssertEqual(results.first?.origin, .cloud)
    }

    /// A visible cloud session's text rows take the owner and the "newer in cloud" label from
    /// its candidate — a hit carries neither, and opening it needs the account.
    func testAVisibleCloudSessionsTextCarriesItsAccountAndLabel() {
        let results = SearchRanker.rank(
            names: [cloudName("cse_1", accountID: "acct-a", newerInCloud: true)],
            query: "rename",
            transcripts: [
                cloudHit("cse_1", snippet: marked("rename"), activity: 1, state: "idle"),
            ]
        )

        let row = results.first { $0.snippet != nil }
        XCTAssertEqual(row?.accountID, "acct-a")
        XCTAssertEqual(row?.newerInCloud, true)
    }
}

private extension SearchResult {
    /// Test-only reach into the associated value, so the session-vs-project assertion above
    /// can be written without spelling out a UUID it does not care about.
    var kindSessionID: UUID? {
        if case .session(let id) = kind { return id }
        return nil
    }
}
