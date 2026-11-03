import XCTest
import FleetKit
@testable import FlightDeck

/// What pressing Return on a result means, decided as a value before anything is launched.
///
/// Pure so the rules are testable without spawning an agent: launching is `SessionStore`'s
/// job, deciding is this type's.
final class SearchActivationTests: XCTestCase {
    private func result(
        kind: SearchResultKind, conversation: String? = nil, project: String = "/w/fd",
        agent: String = "claude", workingDirectory: String = "", transcriptPath: String = ""
    ) -> SearchResult {
        SearchResult(
            id: "r", kind: kind, title: "t", projectName: "fd", projectPath: project,
            tier: .exact, recency: .distantPast, highlightedRanges: [], snippet: nil,
            conversationID: conversation, agent: agent, workingDirectory: workingDirectory,
            transcriptPath: transcriptPath
        )
    }

    func testASessionResultSelectsItsTab() {
        let id = UUID()
        let activation = SearchActivation.plan(
            for: result(kind: .session(id)), openSessions: [], projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .select(id))
    }

    /// Re-resuming a conversation that already has a tab would start a second `claude` on
    /// the same conversation — two processes writing one transcript, which is the collision
    /// the app's pid-keyed registry cannot survive.
    func testAConversationThatAlreadyHasATabSelectsItRatherThanResuming() {
        let tab = UUID()
        let conversation = UUID()
        let activation = SearchActivation.plan(
            for: result(kind: .conversation(conversation.uuidString.lowercased()),
                        conversation: conversation.uuidString.lowercased()),
            openSessions: [SearchActivation.ActiveSession(id: tab, conversationID: conversation)],
            projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .select(tab))
    }

    /// The bug this guards: `UUID.uuidString` is uppercase, and a `SearchResult`'s
    /// conversation id is a lowercase transcript filename stem. A caller filling
    /// `ActiveSession` straight from `pinnedConversationID.uuidString` (no `.lowercased()`)
    /// must still match — comparing as `UUID` rather than as a raw string is what makes that
    /// true no matter which case either side started from.
    func testAConversationThatAlreadyHasATabMatchesRegardlessOfUUIDStringCase() {
        let tab = UUID()
        let conversation = UUID()
        // Built from the uppercase string, exactly as a caller filling `ActiveSession`
        // straight from `session.pinnedConversationID.uuidString` would, with no
        // `.lowercased()` anywhere.
        let openSession = SearchActivation.ActiveSession(
            id: tab, conversationID: UUID(uuidString: conversation.uuidString.uppercased())!
        )

        let activation = SearchActivation.plan(
            // The lowercase transcript filename stem `SearchResult.conversationID` actually
            // carries.
            for: result(kind: .conversation(conversation.uuidString.lowercased()),
                        conversation: conversation.uuidString.lowercased()),
            openSessions: [openSession], projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .select(tab))
    }

    func testAConversationWithNoTabResumesIntoItsProject() {
        let activation = SearchActivation.plan(
            for: result(kind: .conversation("c1"), conversation: "c1"),
            openSessions: [], projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .resume(
            conversationID: "c1", projectPath: "/w/fd", title: "t", agent: .claude,
            workingDirectory: "", transcriptPath: ""
        ))
    }

    /// The user asked for this explicitly: opening a result reopens its project if it is no
    /// longer in the sidebar.
    func testAConversationWhoseProjectHasLeftTheSidebarBringsTheProjectBack() {
        let activation = SearchActivation.plan(
            for: result(kind: .conversation("c1"), conversation: "c1", project: "/w/gone"),
            openSessions: [], projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .addProjectThenResume(
            projectPath: "/w/gone", conversationID: "c1", title: "t", agent: .claude,
            workingDirectory: "", transcriptPath: ""
        ))
    }

    /// A result's own `workingDirectory` and `transcriptPath` pass through unchanged — `plan`
    /// decides only which of `.select`/`.resume`/`.addProjectThenResume` applies, never what
    /// either field means. `SessionStore.openConversation` is what decides an empty
    /// `workingDirectory` falls back to the project root, not this pure step.
    func testAKnownWorkingDirectoryAndTranscriptPathPassThroughUnchanged() {
        let worktree = result(
            kind: .conversation("c1"), conversation: "c1",
            workingDirectory: "/w/fd/.claude/worktrees/fleet-pairing",
            transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"
        )

        let activation = SearchActivation.plan(for: worktree, openSessions: [], projects: ["/w/fd"])

        XCTAssertEqual(activation, .resume(
            conversationID: "c1", projectPath: "/w/fd", title: "t", agent: .claude,
            workingDirectory: "/w/fd/.claude/worktrees/fleet-pairing",
            transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"
        ))
    }

    /// A codex result must plan to resume as codex, not silently launch claude instead.
    func testACodexHitPlansAsCodex() {
        let activation = SearchActivation.plan(
            for: result(
                kind: .conversation("c1"), conversation: "c1", agent: "codex",
                workingDirectory: "/w/fd/.claude/worktrees/feature",
                transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"
            ),
            openSessions: [], projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .resume(
            conversationID: "c1", projectPath: "/w/fd", title: "t", agent: .codex,
            workingDirectory: "/w/fd/.claude/worktrees/feature",
            transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"
        ))
    }

    /// An agent string this build does not recognise must still resume as *something* rather
    /// than crash the search panel — degrading to claude, the same fallback
    /// `TranscriptHit.agent`'s own doc comment specifies for the wire decode.
    func testAnUnrecognisedAgentStringDegradesToClaude() {
        let activation = SearchActivation.plan(
            for: result(kind: .conversation("c1"), conversation: "c1", agent: "some-future-agent"),
            openSessions: [], projects: ["/w/fd"]
        )

        XCTAssertEqual(activation, .resume(
            conversationID: "c1", projectPath: "/w/fd", title: "t", agent: .claude,
            workingDirectory: "", transcriptPath: ""
        ))
    }

    /// Opening a conversation that already has a tab selects it rather than starting a
    /// second `--resume` against a live transcript — two processes appending one file. This
    /// is the branch `FleetService.openConversation` relies on for a phone's `search.open`.
    func testOpenConversationSelectsAnExistingTab() {
        let tab = UUID()
        let conversation = UUID()
        let result = SearchResult(
            id: "conversation:\(conversation.uuidString.lowercased())",
            kind: .conversation(conversation.uuidString.lowercased()),
            title: "auth refactor",
            projectName: "proj",
            projectPath: "/proj",
            tier: .transcript,
            recency: Date(timeIntervalSince1970: 1),
            highlightedRanges: [],
            snippet: "the rename path",
            conversationID: conversation.uuidString.lowercased()
        )

        let plan = SearchActivation.plan(
            for: result,
            openSessions: [.init(id: tab, conversationID: conversation)],
            projects: ["/proj"]
        )

        XCTAssertEqual(plan, .select(tab))
    }

    // MARK: Cloud results

    private let cloudID = CloudSessionID(rawValue: "session_abc12345")
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func cloudResult(
        repo: String? = "acme/app", account: String? = "acct", project: String = ""
    ) -> SearchResult {
        SearchResult(
            id: "conversation:\(cloudID.rawValue)", kind: .conversation(cloudID.rawValue),
            title: "fix login", projectName: "", projectPath: project, tier: .exact,
            recency: t0, highlightedRanges: [], snippet: nil, conversationID: cloudID.rawValue,
            origin: .cloud, repo: repo, branch: "main", cloudState: "idle", accountID: account
        )
    }

    private func link(at date: Date, conversation: UUID = UUID()) -> CloudLink {
        CloudLink(
            cloudID: cloudID, localConversationID: conversation, accountID: "acct",
            checkoutPath: "/w/app", worktreePath: "/w/app-wt", teleportedAt: date
        )
    }

    func testCloudOpenTabSelects() {
        let tab = UUID()
        let plan = SearchActivation.plan(
            for: cloudResult(),
            openSessions: [.init(id: tab, conversationID: UUID(), cloudSessionID: cloudID)],
            projects: []
        )
        XCTAssertEqual(plan, .select(tab))
    }

    func testCloudLinkedAndCurrentResumesLocal() {
        let conversation = UUID()
        let facts = SearchActivation.CloudActivationFacts(
            links: [link(at: t0, conversation: conversation), link(at: t0 - 50)],
            updatedAt: t0, transcriptExists: { _ in true }, worktreeExists: { _ in true }
        )
        let plan = SearchActivation.plan(
            for: cloudResult(), openSessions: [], projects: ["/w/app"], cloud: facts
        )
        XCTAssertEqual(plan, .resume(
            conversationID: conversation.uuidString.lowercased(), projectPath: "/w/app",
            title: "fix login", agent: .claude, workingDirectory: "/w/app-wt", transcriptPath: "",
            accountID: "acct", cloudSessionID: cloudID
        ))
    }

    func testCloudLinkedCheckoutOutsideSidebarAddsProject() {
        let conversation = UUID()
        let facts = SearchActivation.CloudActivationFacts(
            links: [link(at: t0, conversation: conversation)], updatedAt: t0,
            transcriptExists: { _ in true }, worktreeExists: { _ in true }
        )
        let plan = SearchActivation.plan(
            for: cloudResult(), openSessions: [], projects: [], cloud: facts
        )
        XCTAssertEqual(plan, .addProjectThenResume(
            projectPath: "/w/app", conversationID: conversation.uuidString.lowercased(),
            title: "fix login", agent: .claude, workingDirectory: "/w/app-wt", transcriptPath: "",
            accountID: "acct", cloudSessionID: cloudID
        ))
    }

    func testCloudNewerThanLinkTeleportsAgain() {
        let facts = SearchActivation.CloudActivationFacts(
            links: [link(at: t0)], updatedAt: t0 + 1, transcriptExists: { _ in true }, worktreeExists: { _ in true }
        )
        let plan = SearchActivation.plan(
            for: cloudResult(), openSessions: [], projects: ["/w/app"], cloud: facts
        )
        guard case .teleport = plan else { return XCTFail("expected teleport, got \(plan)") }
    }

    func testCloudLinkWithoutTranscriptTeleports() {
        let facts = SearchActivation.CloudActivationFacts(
            links: [link(at: t0)], updatedAt: t0, transcriptExists: { _ in false }, worktreeExists: { _ in true }
        )
        let plan = SearchActivation.plan(
            for: cloudResult(), openSessions: [], projects: ["/w/app"], cloud: facts
        )
        guard case .teleport = plan else { return XCTFail("expected teleport, got \(plan)") }
    }

    /// I1. The transcript is there but its worktree is not: resuming would run claude in the
    /// main checkout, so the session is teleported afresh instead.
    func testCloudLinkWhoseWorktreeIsGoneTeleports() {
        let facts = SearchActivation.CloudActivationFacts(
            links: [link(at: t0)], updatedAt: t0, transcriptExists: { _ in true },
            worktreeExists: { $0 != "/w/app-wt" }
        )
        let plan = SearchActivation.plan(
            for: cloudResult(), openSessions: [], projects: ["/w/app"], cloud: facts
        )
        guard case .teleport = plan else { return XCTFail("expected teleport, got \(plan)") }
    }

    /// I2. The local row of a teleported conversation resumes under the account that teleported
    /// it, and remembers its cloud session, exactly as the cloud row's linked resume does.
    func testLocalRowOfATeleportedConversationCarriesItsOwnerAndCloudSession() {
        let conversation = UUID()
        let row = result(
            kind: .conversation(conversation.uuidString.lowercased()),
            conversation: conversation.uuidString.lowercased(), project: "/w/app"
        )
        let plan = SearchActivation.plan(
            for: row, openSessions: [], projects: ["/w/app"],
            localLink: link(at: t0, conversation: conversation)
        )
        XCTAssertEqual(plan, .resume(
            conversationID: conversation.uuidString.lowercased(), projectPath: "/w/app", title: "t",
            agent: .claude, workingDirectory: "/w/app-wt", transcriptPath: "",
            accountID: "acct", cloudSessionID: cloudID
        ))
    }

    func testCloudWithoutRepoRefuses() {
        let plan = SearchActivation.plan(for: cloudResult(repo: nil), openSessions: [], projects: [])
        XCTAssertEqual(plan, .refuse("This cloud session has no repository to teleport into"))
    }

    /// A cloud row always carries its session id. One that does not names nothing: it is
    /// refused rather than teleported under its row id (`conversation:cse_…`).
    func testCloudWithoutConversationIDRefuses() {
        let row = SearchResult(
            id: "conversation:\(cloudID.rawValue)", kind: .conversation(cloudID.rawValue),
            title: "fix login", projectName: "", projectPath: "", tier: .exact, recency: t0,
            highlightedRanges: [], snippet: nil, conversationID: nil, origin: .cloud,
            repo: "acme/app", branch: "main", cloudState: "idle", accountID: "acct"
        )
        XCTAssertEqual(
            SearchActivation.plan(for: row, openSessions: [], projects: []),
            .refuse(SearchActivation.cloudSessionGone)
        )
    }

    func testCloudWithoutAccountRefuses() {
        let plan = SearchActivation.plan(for: cloudResult(account: nil), openSessions: [], projects: [])
        XCTAssertEqual(plan, .refuse("This cloud session's account is not signed in on this Mac"))
    }

    func testCloudUnmatchedPlansPicker() {
        let plan = SearchActivation.plan(for: cloudResult(), openSessions: [], projects: [])
        XCTAssertEqual(plan, .teleport(TeleportPlan(
            cloudID: cloudID, accountID: "acct", title: "fix login", repo: "acme/app",
            branch: "main", checkout: nil
        )))
    }

    func testCloudMatchedCheckoutIsCarried() {
        let plan = SearchActivation.plan(
            for: cloudResult(project: "/w/app"), openSessions: [], projects: ["/w/app"]
        )
        guard case .teleport(let teleport) = plan else { return XCTFail("expected teleport") }
        XCTAssertEqual(teleport.checkout, "/w/app")
    }
}
