import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// That a tab actually *runs* as its account, and that a tab whose account is gone does not
/// run at all.
///
/// Everything before this task was bookkeeping — a field on `Session`, a key on a registry,
/// a root for a watcher. This is the file that pins the two facts a user can feel: the shell
/// is handed the variable that binds it to a home, and a login that no longer resolves is
/// refused with a name rather than silently downgraded to somebody else's.
@MainActor
final class AccountLaunchTests: XCTestCase {
    // MARK: - The variable

    func testTheAccountVariableIsMergedIntoTheSessionEnvironment() {
        let store = PreferencesStore(persistence: nil)
        store.preferences.shell.environment = ["FOO": "bar"]
        let account = AgentAccount(agent: .claude, displayName: "W", home: URL(fileURLWithPath: "/tmp/w"))
        let environment = store.sessionEnvironment(for: account, inherited: [:])
        XCTAssertEqual(environment["FOO"], "bar")
        XCTAssertEqual(environment["CLAUDE_CONFIG_DIR"], "/tmp/w")
    }

    /// The account wins over a variable the user typed into the Shell pane: the pane cannot be
    /// allowed to silently repoint a tab at another login.
    func testTheAccountOverridesAHandTypedVariable() {
        let store = PreferencesStore(persistence: nil)
        store.preferences.shell.environment = ["CLAUDE_CONFIG_DIR": "/tmp/typed"]
        let account = AgentAccount(agent: .claude, displayName: "W", home: URL(fileURLWithPath: "/tmp/w"))
        XCTAssertEqual(store.sessionEnvironment(for: account, inherited: [:])["CLAUDE_CONFIG_DIR"], "/tmp/w")
    }

    /// No account is not the same as a wrong one: a store with nothing to resolve must hand
    /// the shell exactly what it handed it before accounts existed, plus the scrollback
    /// budget every session's shell carries regardless of account or agent.
    func testNoAccountLeavesTheEnvironmentUntouched() {
        let store = PreferencesStore(persistence: nil)
        store.preferences.shell.environment = ["FOO": "bar"]
        XCTAssertEqual(
            store.sessionEnvironment(inherited: [:]),
            ["FOO": "bar", "FD_OUTLOG_BUDGET": String(store.scrollbackBudgetBytes)]
        )
    }

    // MARK: - Refusing a login that is gone

    func testAMissingAccountIsReportedRatherThanSubstituted() async {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = []
        preferences.preferences.storedProjectSettings = ["/p": ProjectSettings(accounts: [.claude: .account(UUID())])]
        let store = makeStore(preferences)

        let result = await store.createSession(agent: .claude, in: "/p")
        guard case .failure(let error) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(error, .accountMissing("Claude"))
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty,
                      "a tab under the wrong login is worse than no tab")
    }

    /// The tombstoned half of the same refusal, which the test above cannot reach: it names a
    /// wholly unknown id, and a tombstone is not unknown — `account(id:)` still answers it.
    ///
    /// Two readers look at an assignment, and they used to disagree about this one:
    /// `launchAccount`'s guard asked `account(id:) == nil` (false for a tombstone, so it let
    /// the launch through) while `account(for:project:)` answered nil (so the launch found "no
    /// account to name", set no home variable, and started the agent in its built-in home).
    /// A project that names a login must never quietly launch as a different one.
    func testAnAssignmentNamingARemovedAccountIsReportedRatherThanSubstituted() async {
        let (preferences, work) = configured(.claude)
        let spare = AgentAccount(agent: .claude, displayName: "Spare", home: home("spare"))
        preferences.preferences.accounts = [work, spare]
        preferences.preferences.storedProjectSettings = [
            projectURL.path: ProjectSettings(accounts: [.claude: .account(work.id)])
        ]
        // Directly, not through `markAccountRemoved`: that clears the assignment as it goes,
        // and the assignment is the thing under test. Both states are reachable — a snapshot
        // written by an older build, or any future write path that forgets the clearing.
        preferences.preferences.accounts[0].removedAt = Date()

        let result = await makeStore(preferences).createSession(agent: .claude, in: projectURL.path)

        guard case .failure(let error) = result else {
            return XCTFail("expected a failure, not a launch under `spare`")
        }
        XCTAssertEqual(error, .accountMissing("Claude"))
    }

    /// The codex half, and the ordering that matters: the account is resolved before anything
    /// is negotiated, so a broken login never reaches `prepare` and never spawns an
    /// app-server to prepare against.
    func testABrokenAccountIsRefusedBeforeCodexIsTouched() async {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = []
        preferences.preferences.storedProjectSettings = ["/p": ProjectSettings(accounts: [.codex: .account(UUID())])]
        let store = makeStore(preferences)

        let result = await store.createSession(agent: .codex, in: "/p")
        guard case .failure(let error) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(error, .accountMissing("Codex"))
        XCTAssertEqual(store.codexServerRequestsForTesting, 0,
                       "a login that cannot launch must not start an app-server")
        XCTAssertFalse(store.hasCodexStackForTesting)
    }

    /// A home the user moved or deleted. Refused rather than handed to the agent, which would
    /// happily create the directory again and start a logged-out session in it — the wrong
    /// login wearing the right name.
    func testAnAccountWhoseHomeIsGoneIsRefusedRatherThanRecreated() async {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let work = AgentAccount(agent: .claude, displayName: "Work", home: missing)
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [work]
        let store = makeStore(preferences)

        let result = await store.createSession(agent: .claude, in: "/p")
        guard case .failure(let error) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(error, .accountHomeMissing("Work"))
        XCTAssertEqual(error.errorDescription?.contains("Relocate"), true,
                       "the alert has to say what to do about it")
    }

    /// `newSession` has no `Result` to return — it is claude's synchronous path, and 140-odd
    /// call sites treat it as infallible. The refusal therefore reaches the user through the
    /// same reporter `createSession` uses, and the only observable difference is that no tab
    /// appears.
    func testTheSynchronousPathRefusesABrokenAccountThroughTheReporter() {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = []
        preferences.preferences.storedProjectSettings = ["/p": ProjectSettings(accounts: [.claude: .account(UUID())])]
        let store = makeStore(preferences)

        store.newSession(in: URL(fileURLWithPath: "/p", isDirectory: true))

        XCTAssertEqual(reporter.reported, [.accountMissing("Claude")],
                       "a refusal nobody is told about is the silent wrong-login bug again")
        XCTAssertTrue(store.repos.isEmpty, "no tab, and no project to hold one")
    }

    // MARK: - Stamping the account at creation

    /// The stamp itself. Without it every tab created today persists `accountID: nil` — the
    /// built-in home — and the whole feature no-ops for new tabs while every other test still
    /// passes, because `resolvedAccountID` normalises nil to the built-in account and nothing
    /// downstream can tell the difference until the default changes.
    func testANewTabIsStampedWithTheAccountItRunsAs() throws {
        let (preferences, work) = configured(.claude)
        let store = makeStore(preferences)

        let session = store.newSession(in: projectURL)

        XCTAssertEqual(session.accountID, work.id)
        XCTAssertEqual(store.repos.first?.sessions.first?.accountID, work.id,
                       "the filed tab carries it, not just the value handed back")
    }

    /// The project's explicit choice, not merely the top of the list — the stamp has to record
    /// what actually launched, or a later reassignment retroactively rewrites where an
    /// existing tab's conversation is believed to live.
    func testTheStampFollowsTheProjectsChoiceRatherThanTheDefault() {
        let (preferences, top) = configured(.claude)
        let chosen = AgentAccount(agent: .claude, displayName: "Chosen", home: home("chosen"))
        preferences.preferences.accounts = [top, chosen]
        preferences.preferences.storedProjectSettings = [
            projectURL.path: ProjectSettings(accounts: [.claude: .account(chosen.id)])
        ]
        let store = makeStore(preferences)

        XCTAssertEqual(store.newSession(in: projectURL).accountID, chosen.id)
    }

    /// Codex's creation path stamps the same way, and keeps the stamp across the rebuild that
    /// pins the tab to the thread codex named.
    func testACodexTabIsStampedWithTheAccountItRunsAs() async throws {
        let (preferences, work) = configured(.codex)
        let store = makeStore(preferences)
        // `/r/t.jsonl` above does not exist on disk; stubbed true so creation reaches
        // success rather than tripping `prepare`'s history-contract check.
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport()), rolloutExists: { _ in true }),
            for: .codex, account: work.id
        )

        let result = await store.createSession(agent: .codex, in: projectURL.path)

        guard case .success(let id) = result else { return XCTFail("expected a tab") }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.accountID, work.id)
    }

    /// The New Session dropdown's whole point (Task 14): naming an account explicitly must
    /// reach the tab it creates even when it disagrees with what the project would have
    /// resolved on its own — that disagreement is exactly what the dropdown exists to let
    /// past. Goes through `createFromMenu`, the same entry point the dropdown's `Button`
    /// calls, not the lower-level `createSession` the earlier stamping tests use.
    func testAnExplicitlyChosenAccountReachesTheStamp() async throws {
        let (preferences, top) = configured(.claude)
        let chosen = AgentAccount(agent: .claude, displayName: "Chosen", home: home("chosen"))
        preferences.preferences.accounts = [top, chosen]
        let store = makeStore(preferences)
        store.newSession(in: projectURL)   // an active project to add the chosen tab beside

        let created = await store.createFromMenu(
            agent: .claude, chooseFolder: { XCTFail("must not prompt"); return nil },
            account: chosen.id
        )

        let tab = try XCTUnwrap(created, "the dropdown's choice must still produce a tab")
        XCTAssertEqual(tab.accountID, chosen.id,
                       "the account clicked in the dropdown, not the project's own default")
        XCTAssertNotEqual(chosen.id, top.id, "the fixture must actually disagree with the default")
    }

    // MARK: - Pool assignments lease (unify brief R8)

    private final class NoticeSpy: Notifying {
        var notices: [(id: UUID, title: String, body: String)] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) {
            notices.append((sessionID, title, body))
        }
        func withdraw(sessionID: UUID) {}
    }

    /// A project assigned a two-account claude pool, a ledger that knows the pool, and a store
    /// whose resolver leases from that ledger rather than the app-wide one.
    private func pooled() -> (SessionStore, CapacityLedger, AgentAccount, AgentAccount, NoticeSpy) {
        let first = AgentAccount(agent: .claude, displayName: "First", home: home("first"))
        let second = AgentAccount(agent: .claude, displayName: "Second", home: home("second"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [
            .pool(AccountPool(id: "team", label: "Team", agent: .claude, members: [first, second])),
        ])
        preferences.preferences.storedProjectSettings = [
            projectURL.path: ProjectSettings(accounts: [.claude: .pool("team")])
        ]
        let fixed = Date()
        let ledger = CapacityLedger(now: { fixed })
        ledger.configure(pools: preferences.effectivePools,
                         accounts: preferences.preferences.accounts.map(CapacityPreferences.accountRef))
        let store = makeStore(preferences)
        store.accountResolver = AccountResolver(preferences: preferences, ledger: ledger)
        let spy = NoticeSpy()
        store.notifier = spy
        return (store, ledger, first, second, spy)
    }

    private func reading(_ account: AgentAccount, _ utilization: Double) -> UsageReading {
        UsageReading(account: CapacityPreferences.accountRef(account),
                     windows: [UsageWindow(name: "5h", utilization: utilization, resetsAt: nil)],
                     readAt: Date(), source: "test", hardRejection: false)
    }

    /// The lease is taken at creation, held for the tab's life, and given back when it closes.
    func testATabOnAPoolProjectLeasesAMemberAndClosingGivesItBack() throws {
        let (store, ledger, first, _, _) = pooled()
        let session = store.newSession(in: projectURL)
        XCTAssertEqual(session.accountID, first.id)
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1)
        XCTAssertEqual(store.accountResolver?.leases(heldBy: session.id).count, 1)

        store.closeSession(session.id)
        XCTAssertEqual(ledger.activeLeases(pool: "team"), [])
    }

    /// The point of leasing: once the first member passes soft, the next tab lands on another.
    func testATabSkipsAPoolMemberOverSoft() async throws {
        let (store, ledger, first, second, _) = pooled()
        ledger.ingest(reading(first, 0.9))
        let result = await store.createSession(agent: .claude, in: projectURL.path)
        let id = try result.get()
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.accountID, second.id)
        XCTAssertEqual(ledger.activeLeases(pool: "team").map(\.account.id), [second.id],
                       "createSession leases once, not again inside newSession")
    }

    /// ⌘N in a pool project launches through the pool. Its menu row used to name the pool's
    /// first member as the account, which skipped the lease and opened every tab on that
    /// member, however far over its limit it was.
    func testTheNewSessionChordOnAPoolProjectLeasesInsteadOfNamingTheFirstMember() async throws {
        let (store, ledger, first, second, _) = pooled()
        ledger.ingest(reading(first, 0.99))
        ledger.ingest(reading(second, 0.1))
        let preferences = try XCTUnwrap(store.preferences)
        let rows = NewSessionMenuModel.rows(project: projectURL.path, preferences: preferences)
        guard case .submenu(_, let leaves)? = rows.first else { return XCTFail("expected a submenu, got \(rows)") }
        let chorded = leaves.compactMap { row -> (String, UUID?, Bool)? in
            guard case .item(let title, _, let account, let checked, [.command]?) = row else { return nil }
            return (title, account, checked)
        }
        XCTAssertEqual(chorded.count, 1)
        XCTAssertEqual(chorded.first?.0, "Team", "the pool row wears ⌘N")
        XCTAssertNil(chorded.first?.1, "the pool row names no account")
        XCTAssertEqual(chorded.first?.2, true)

        let id = try await store.createSession(agent: .claude, in: projectURL.path, account: chorded.first?.1).get()
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.accountID, second.id)
        XCTAssertEqual(ledger.activeLeases(pool: "team").map(\.account.id), [second.id])
    }

    /// No member under hard: the tab still opens, on the member with most headroom, and the
    /// user is told — never blocked silently, never moved off the pool.
    func testWhenEveryMemberIsOverHardTheTabStartsAndTheUserIsTold() throws {
        let (store, ledger, first, second, spy) = pooled()
        ledger.ingest(reading(first, 0.99))
        ledger.ingest(reading(second, 0.97))
        let session = store.newSession(in: projectURL)
        XCTAssertEqual(session.accountID, second.id)
        XCTAssertEqual(spy.notices.map(\.id), [session.id])
        XCTAssertTrue(spy.notices.first?.title.contains("Team") ?? false)
    }

    /// A refusal after the lease was taken must give it back, or the pool leaks a lease per
    /// failed click.
    func testARefusedPoolLaunchGivesItsLeaseBack() async {
        let (store, ledger, first, _, _) = pooled()
        try? FileManager.default.removeItem(at: first.home)
        let result = await store.createSession(agent: .claude, in: projectURL.path)
        guard case .failure(let error) = result else { return XCTFail("expected a refusal") }
        XCTAssertEqual(error, .accountHomeMissing("First"))
        XCTAssertEqual(ledger.activeLeases(pool: "team"), [])
    }

    /// A tab on any member of its project's pool is on the project's login: leasing spreads
    /// tabs across members, and marking all but the first would mark the feature working.
    func testATabOnAnyMemberOfItsProjectsPoolIsNotMismatched() throws {
        let (store, ledger, first, _, _) = pooled()
        ledger.ingest(reading(first, 0.9))
        let session = store.newSession(in: projectURL)
        XCTAssertNotEqual(session.accountID, first.id)
        XCTAssertFalse(store.accountMismatchedSessionIDs.contains(session.id))
    }

    // MARK: - Tab leases follow the agent process (round 2, items 8 and 9)

    /// A tab restored after a relaunch never passes through `launchAccount`, and the ledger is in
    /// memory, so before this the pool counted none of them. Once the restored tab's agent runs,
    /// it leases again — on the account the tab is STAMPED with, even when the ledger would now
    /// pick another member: the running agent's conversation lives in that account's home.
    func testARestoredTabReLeasesTheAccountItRunsAsOnceItsAgentRuns() throws {
        let (pooledStore, ledger, first, second, _) = pooled()
        let preferences = try XCTUnwrap(pooledStore.preferences)
        let persistence = StubPersistence()
        let id = UUID()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: id, title: "s", workingDirectory: projectURL.path,
                             pinnedConversationID: UUID(), accountID: second.id)],
            sessionCounter: 1
        )
        let store = makeStore(preferences, persistence: persistence)
        store.accountResolver = AccountResolver(preferences: preferences, ledger: ledger)
        var running = false
        store.agentProcessRunning = { _, _ in running }
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        ledger.ingest(reading(first, 0.1))   // a fresh lease would pick `first`

        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team"), [], "no agent yet, no lease")

        running = true
        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team").map(\.account.id), [second.id])
        XCTAssertEqual(store.accountResolver?.leases(heldBy: id).count, 1)

        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1, "re-taken once, not every sweep")
    }

    /// The lease follows the agent, not the tab: an exited agent gives it back after the grace,
    /// and running the agent again in the same tab re-takes it on the same account.
    func testATabsLeaseIsReleasedWhenItsAgentExitsAndRetakenWhenItRunsAgain() throws {
        let (store, ledger, _, _, _) = pooled()
        var clock = Date()
        store.now = { clock }
        var running = true
        store.agentProcessRunning = { _, _ in running }
        let session = store.newSession(in: projectURL)
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1)

        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1, "a running agent keeps its launch lease")

        running = false
        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1, "inside the grace a booting tab keeps it")
        clock += SessionStore.tabLeaseReleaseGrace
        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team"), [], "an exited agent no longer counts")

        running = true
        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team").map(\.account.id), [session.accountID])
    }

    /// The scheduled sweep probes off the main thread — the probe reads a pidfile and walks the
    /// process tree, and main is where the fleet server answers the phone — and applies what
    /// it found back on main.
    func testTheScheduledSweepProbesOffMainAndAppliesOnIt() async {
        let (store, ledger, _, _, _) = pooled()
        var clock = Date()
        store.now = { clock }
        final class Flag: @unchecked Sendable { var value = -1 }
        let probedOnMain = Flag()
        store.agentProcessRunning = { _, _ in
            probedOnMain.value = Thread.isMainThread ? 1 : 0
            return false
        }
        _ = store.newSession(in: projectURL)
        store.reconcileTabLeases()   // starts the grace
        clock += SessionStore.tabLeaseReleaseGrace + SessionStore.tabLeaseSweepInterval
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1)

        store.maintenanceTickForTesting()
        XCTAssertEqual(ledger.activeLeases(pool: "team").count, 1, "the answer is still on its way")
        let deadline = Date().addingTimeInterval(5)
        while !ledger.activeLeases(pool: "team").isEmpty, Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ledger.activeLeases(pool: "team"), [], "released once the probe landed")
        XCTAssertEqual(probedOnMain.value, 0, "probed off main")
    }

    /// A tab explicitly started on an account outside its project's pool runs on no pool; a
    /// sweep must not count it against one.
    func testARunningTabOnAnAccountOutsideItsPoolTakesNoLease() {
        let (store, ledger, _, _, _) = pooled()
        let outside = AgentAccount(agent: .claude, displayName: "Outside", home: home("outside"))
        store.preferences?.preferences.accounts.append(outside)
        store.agentProcessRunning = { _, _ in true }
        _ = store.newSession(in: projectURL, account: outside.id)
        store.reconcileTabLeases()
        XCTAssertEqual(ledger.activeLeases(pool: "team"), [])
    }

    // MARK: - The sidebar's account-mismatch marker

    /// `accountMismatchedSessionIDs` is what actually decides which sessions get
    /// `SessionSidebar`'s marker — `SidebarRow.accountMismatched` (a pure `UUID?` comparison)
    /// and `PreferencesStore.resolvedAccounts` are each covered on their own elsewhere, but
    /// neither test exercises the wiring here: which session field feeds which side of the
    /// comparison, and against which project. A swapped argument or a wrong field would pass
    /// both of those tests and this whole suite while silently marking every tab, or none.
    ///
    /// The common case first: a tab running as its own project's current default carries no
    /// marker.
    func testASessionMatchingItsProjectAccountIsNotMismatched() {
        let (preferences, _) = configured(.claude)
        let store = makeStore(preferences)
        let session = store.newSession(in: projectURL)

        XCTAssertFalse(store.accountMismatchedSessionIDs.contains(session.id))
    }

    /// A tab explicitly stamped with one login, left in a project whose own (unassigned)
    /// default resolves to another — exactly what the marker exists to surface.
    func testASessionOnADifferentAccountThanItsProjectIsMismatched() {
        let (preferences, top) = configured(.claude)
        let other = AgentAccount(agent: .claude, displayName: "Other", home: home("other"))
        preferences.preferences.accounts = [top, other]
        let store = makeStore(preferences)

        let session = store.newSession(in: projectURL, account: other.id)

        XCTAssertNotEqual(other.id, top.id, "the fixture must actually disagree with the default")
        XCTAssertTrue(store.accountMismatchedSessionIDs.contains(session.id))
    }

    /// The set is memoized for the sidebar's per-render read, so it must follow both inputs: a
    /// preferences change (the account the project resolves to) and a repos change.
    func testMismatchSetFollowsPreferencesAndSessionChangesDespiteMemoization() {
        let (preferences, top) = configured(.claude)
        let other = AgentAccount(agent: .claude, displayName: "Other", home: home("other"))
        preferences.preferences.accounts = [top, other]
        let store = makeStore(preferences)
        let session = store.newSession(in: projectURL, account: other.id)

        XCTAssertTrue(store.accountMismatchedSessionIDs.contains(session.id))
        XCTAssertTrue(store.accountMismatchedSessionIDs.contains(session.id), "second read is the memo")

        // Preferences: assign the project to `other`, so the tab now matches.
        preferences.setProjectSettings(projectURL.path, ProjectSettings(accounts: [.claude: .account(other.id)]))
        XCTAssertFalse(store.accountMismatchedSessionIDs.contains(session.id))

        // Repos: a new mismatching tab appears.
        let second = store.newSession(in: projectURL, account: top.id)
        XCTAssertTrue(store.accountMismatchedSessionIDs.contains(second.id))
    }

    /// The badge's popover names both sides of the same comparison: the tab's login and the
    /// account its project picks, and the switch button targets the project's account.
    func testTheMismatchSummaryNamesTheTabsAndTheProjectsAccount() throws {
        let (preferences, top) = configured(.claude)
        let other = AgentAccount(agent: .claude, displayName: "Other", home: home("other"))
        preferences.preferences.accounts = [top, other]
        let store = makeStore(preferences)
        let session = store.newSession(in: projectURL, account: other.id)

        let summary = try XCTUnwrap(store.accountMismatchSummary(for: session.id))
        XCTAssertEqual(summary.tabAccount, .account(id: other.id.uuidString, name: "Other"))
        XCTAssertEqual(summary.project, .account(id: top.id.uuidString, name: top.displayName))
        XCTAssertEqual(summary.projectTarget, top.id.uuidString)
    }

    /// A pool project's side is the pool and its members, and the switch targets the pool, so
    /// the move leases a member under its limit rather than naming one.
    func testTheMismatchSummaryOfAPoolProjectNamesThePool() throws {
        let (store, _, first, second, _) = pooled()
        let outside = AgentAccount(agent: .claude, displayName: "Outside", home: home("outside"))
        store.preferences?.preferences.accounts.append(outside)
        let session = store.newSession(in: projectURL, account: outside.id)

        let summary = try XCTUnwrap(store.accountMismatchSummary(for: session.id))
        XCTAssertEqual(summary.tabAccount, .account(id: outside.id.uuidString, name: "Outside"))
        XCTAssertEqual(summary.project, .pool(id: "team", label: "Team",
                                              members: [first.displayName, second.displayName]))
        XCTAssertEqual(summary.projectTarget, "team")
        XCTAssertEqual(summary.projectTargetLabel, "pool Team")
    }

    /// The "Or move to" list leaves out the tab's own account and the project's target (it has
    /// its own button), and lists each account once even when a pool and the top level both
    /// carry it.
    func testThePopoversOtherTargetsSkipTheCurrentAndTheProjectsChoice() {
        func choice(_ id: String, current: Bool = false, state: String = "underSoft") -> WireAccountChoice {
            WireAccountChoice(id: id, displayName: id.uppercased(), email: nil, state: state, isCurrent: current)
        }
        let choices = WireAccountChoices(
            agent: "claude", current: "a", assignedPool: nil,
            pools: [WireAccountPoolChoice(id: "team", label: "Team", isAssigned: false,
                                          members: [choice("b"), choice("c", state: "overHard")])],
            accounts: [choice("a", current: true), choice("b"), choice("d")])
        let summary = AccountMismatchSummary(agent: .claude, tabAccount: .account(id: "a", name: "A"),
                                             projectName: "p", project: .account(id: "d", name: "D"))

        let targets = SessionAccountPopoverContent.otherTargets(choices, summary: summary)
        XCTAssertEqual(targets.map(\.id), ["team", "b", "c"])
        XCTAssertEqual(targets.map(\.isOver), [false, false, true])
        XCTAssertEqual(targets.last?.detail, "over limit")
    }

    /// Degrades to nothing rather than guessing, the same as `conflictedSessionIDs` does —
    /// there is nothing to resolve a mismatch against without a `PreferencesStore`.
    func testWithNoPreferencesStoreNothingIsEverMismatched() {
        let store = SessionStore(provider: nil, persistence: nil)
        store.newSession(in: projectURL)

        XCTAssertTrue(store.accountMismatchedSessionIDs.isEmpty)
    }

    // MARK: - What the shell is actually launched with

    func testTheLaunchedShellCarriesItsAccountsVariable() throws {
        let (preferences, work) = configured(.claude)
        let provider = RecordingProvider()
        retained.append(provider)
        let store = makeStore(preferences, provider: provider)

        store.newSession(in: projectURL)

        XCTAssertEqual(
            provider.configs.last?.environmentVariables["CLAUDE_CONFIG_DIR"], work.home.path,
            "the pty is where the account stops being bookkeeping"
        )
    }

    /// The default account's variable is written out, not left implicit.
    ///
    /// `CLAUDE_CONFIG_DIR=~/.claude` is exactly equivalent to setting nothing, which makes
    /// "skip it for the built-in account" a tempting simplification — and a silent one, since
    /// every other test here uses a *configured* account and would still pass. It is not
    /// equivalent: unset means the agent inherits whatever Flight Deck itself was launched
    /// with, so a Flight Deck started from a shell that exports `CLAUDE_CONFIG_DIR` would put
    /// every default-account tab on someone else's login. Always stating it removes the
    /// inheritance entirely.
    func testTheDefaultAccountsVariableIsStatedExplicitlyRatherThanInherited() {
        let builtIn = AgentAccount(
            agent: .claude, displayName: "Default", home: AgentID.claude.builtInHome
        )
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [builtIn]
        let provider = RecordingProvider()
        retained.append(provider)
        let store = makeStore(preferences, provider: provider)

        store.newSession(in: projectURL)

        XCTAssertEqual(
            provider.configs.last?.environmentVariables["CLAUDE_CONFIG_DIR"],
            AgentID.claude.builtInHome.path,
            "the built-in home must be spelled out, never left to the launch environment"
        )
    }

    /// **The seam the hook feature first shipped broken through: the writer side of the event
    /// log and the reader side are named in two different places, and nothing made them
    /// meet.**
    ///
    /// `ClaudeAdapter` names the directory; `SessionStore`'s `HookEventWatcher` tails it.
    /// Each half had a unit test of its own against a hand-written literal, and both passed
    /// while the variable reached no launched session at all — it was set only on
    /// `ClaudeAdapter.environment(for:)`, whose sole production consumer is `ToolRunner`'s
    /// Tools-menu path. `record.sh` exits on its first line without it, so `events.ndjson`
    /// was never written and every claude tab stayed `.unknown` for the life of the process.
    ///
    /// Asserted against `ClaudePluginLocation.eventDirectory` itself rather than against a
    /// literal, deliberately: a literal here would re-open the same seam one level up.
    func testTheLaunchedShellIsToldWhereToReportHookEvents() {
        let (preferences, _) = configured(.claude)
        let provider = RecordingProvider()
        retained.append(provider)
        let store = makeStore(preferences, provider: provider)

        store.newSession(in: projectURL)

        XCTAssertEqual(
            provider.configs.last?.environmentVariables["FLIGHT_DECK_EVENT_DIR"],
            ClaudePluginLocation.eventDirectory.path,
            "the watcher tails this exact directory — the hook script must write to it"
        )
    }

    /// A restored tab is launched too, and under the login it was created with rather than
    /// today's default — `restore` goes through the same `insertSession`.
    func testARestoredTabIsRelaunchedUnderTheAccountItWasCreatedWith() {
        let (preferences, work) = configured(.claude)
        let other = AgentAccount(agent: .claude, displayName: "Other", home: home("other"))
        preferences.preferences.accounts = [other, work]   // `other` is now the default
        let provider = RecordingProvider()
        retained.append(provider)
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: UUID(), title: "s", workingDirectory: projectURL.path,
                             pinnedConversationID: UUID(), accountID: work.id)],
            sessionCounter: 1
        )
        let store = makeStore(preferences, provider: provider, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        XCTAssertEqual(provider.configs.last?.environmentVariables["CLAUDE_CONFIG_DIR"], work.home.path)
    }

    /// Removing an account does not rewrite the tabs that ran as it — `markAccountRemoved`
    /// tombstones the record and clears project *assignments*, while `Session.accountID` is
    /// history and must stay what it was. The tombstone itself is purged at launch, before
    /// restore runs, so by the time a tab like this one restores its login is genuinely gone,
    /// not merely tombstoned. So a restored tab can name a login that is gone, and relaunching
    /// it in the built-in home would resume a conversation living in the deleted account's
    /// directory, find nothing, and quietly start a fresh one. That is the same silent
    /// substitution creation already refuses, arriving through the one door creation does not
    /// guard.
    ///
    /// Both tabs come back in one restore, deliberately: the healthy one is the control that
    /// proves the refusal is aimed rather than a blanket "restore stopped resuming things".
    func testARestoredTabWhoseLoginWasDeletedIsNotRelaunchedAsAnotherLogin() throws {
        let (preferences, work) = configured(.claude)
        let healthy = UUID(), orphan = UUID()
        let provider = RecordingProvider()
        retained.append(provider)
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: healthy, title: "healthy", workingDirectory: projectURL.path,
                      pinnedConversationID: UUID(), accountID: work.id),
                // The login this one ran as was deleted between runs.
                .init(id: orphan, title: "orphan", workingDirectory: projectURL.path,
                      pinnedConversationID: UUID(), accountID: UUID()),
            ],
            sessionCounter: 2
        )
        let store = makeStore(preferences, provider: provider, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        // The tab is still there. A tab that vanished at relaunch would be its own bug: the
        // user has to be able to see which tabs this hit, read their titles, and close them.
        XCTAssertEqual(store.repos.flatMap(\.sessions).map(\.id), [healthy, orphan])

        XCTAssertEqual(provider.configs.count, 2)
        let restored = provider.configs[0], refused = provider.configs[1]
        XCTAssertEqual(restored.environmentVariables["CLAUDE_CONFIG_DIR"], work.home.path)
        XCTAssertEqual(restored.initialInput?.isEmpty, false, "the healthy tab still resumes")

        XCTAssertNil(refused.environmentVariables["CLAUDE_CONFIG_DIR"],
                     "no variable at all beats one naming somebody else's home")
        // **The hook-event directory is NOT keyed on having an account**, and this is the one
        // launch in the suite that genuinely has none. Hanging it off the account branch would
        // be the same silent, total failure the variable already shipped with once — no
        // `events.ndjson`, every tab `.unknown` forever — reached by a narrower route.
        XCTAssertEqual(refused.environmentVariables["FLIGHT_DECK_EVENT_DIR"],
                       ClaudePluginLocation.eventDirectory.path,
                       "a tab with no login still reports its lifecycle")
        XCTAssertEqual(refused.initialInput, "",
                       "nothing may be typed into a tab that cannot launch as itself")
        XCTAssertEqual(store.watchedSessionIDs, [healthy],
                       "observation has to agree with the launch, and this one did not launch")
        XCTAssertEqual(reporter.reported, [.accountMissing("Claude")],
                       "a refusal nobody is told about is the silent wrong-login bug again")
    }

    /// A deleted login usually takes several tabs with it, and five identical sheets is not
    /// five times the information.
    func testEveryTabOnADeletedLoginRaisesOneAlert() {
        let (preferences, _) = configured(.claude)
        let gone = UUID()
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: (0..<3).map { i in
                .init(id: UUID(), title: "t\(i)", workingDirectory: projectURL.path,
                      pinnedConversationID: UUID(), accountID: gone)
            },
            sessionCounter: 3
        )
        let store = makeStore(preferences, persistence: persistence)

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 3)
        XCTAssertEqual(reporter.reported, [.accountMissing("Claude")])
    }

    /// The app-server has to live in the same home as the tabs it serves: it is the process
    /// that writes `session_index.jsonl`, and a stack tailing one home while its process
    /// writes another sees no renames at all.
    func testTheCodexAppServerIsSpawnedInTheHomeItsStackTails() throws {
        let (preferences, work) = configured(.codex)
        let store = makeStore(preferences)

        _ = store.adapter(for: .codex, account: work.id)

        let spawned = try XCTUnwrap(store.codexTransportHomeForTesting(account: work.id))
        XCTAssertEqual(spawned, work.home)
        XCTAssertEqual(CodexNameWatcher.indexURL(forHome: spawned), store.codexIndexURL(for: work.id))
    }

    // MARK: - One registry pass per beat

    /// Every account has its own watcher, and each used to run the whole merged registry pass
    /// (reconcile, commit, every flush) from its own report: three accounts meant three passes
    /// per beat, six meant twelve a second at the foreground cadence. The pass now runs once
    /// at the end of the beat, over the union of every account's rows. Driven through
    /// `WatchClock.fire()`, the seam the beat itself uses, so nothing sleeps.
    func testAllAccountWatchersInOneBeatProduceOneMergedPass() async throws {
        let (store, gate) = try storeWithThreeAccounts()
        gate.open()
        let before = store.registryApplyCountForTesting

        store.watchClock.fire()
        try await waitUntil { store.registryApplyCountForTesting > before }
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting - before, 1,
                       "three watchers scanned, one merged pass")
        store.watchClock.fire()
        try await waitUntil { store.registryApplyCountForTesting - before > 1 }
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting - before, 2,
                       "and a quiet beat still runs it: the beat is the retry tick")
    }

    /// The pass runs when the beat's last scan lands, with no second beat needed: a `waiting`
    /// edge is as late as the scan and no later.
    func testTheMergedPassRunsWhenTheLastAccountsScanLands() async throws {
        let (store, gate) = try storeWithThreeAccounts()
        let before = store.registryApplyCountForTesting

        let began = Date()
        store.watchClock.fire()
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "the beat waited for a scan")
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting, before,
                       "two accounts have landed and the third has not")

        gate.open()
        try await waitUntil { store.registryApplyCountForTesting > before }
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting - before, 1)
    }

    /// A pass without an account's rows reads its tabs as having no agent, so none runs until
    /// every account has been scanned once.
    func testNoPassRunsBeforeEveryAccountHasBeenScanned() async throws {
        let (store, gate) = try storeWithThreeAccounts()
        let before = store.registryApplyCountForTesting

        store.watchClock.fire()
        try await settle()
        store.watchClock.fire()
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting, before)

        gate.open()
        try await waitUntil { store.registryApplyCountForTesting > before }
    }

    /// One account's slow disk must not stop the beat's time-driven work (stuck-prompt ladders,
    /// retries), and must not turn one beat into several passes.
    func testASlowScanStillLeavesOnePassPerBeat() async throws {
        let (store, gate) = try storeWithThreeAccounts()
        gate.open()
        let start = store.registryApplyCountForTesting
        store.watchClock.fire()
        try await waitUntil { store.registryApplyCountForTesting > start }
        try await settle()

        gate.close()
        let before = store.registryApplyCountForTesting
        store.watchClock.fire()
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting, before, "still waiting on the slow one")
        store.watchClock.fire()
        XCTAssertEqual(store.registryApplyCountForTesting - before, 1,
                       "the next beat runs the one it was waiting on")

        gate.open()
        try await waitUntil { store.registryApplyCountForTesting - before > 1 }
        try await settle()
        XCTAssertEqual(store.registryApplyCountForTesting - before, 2)
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    /// Three claude accounts with a tab and a status file each. The third account's scan waits
    /// at the returned gate.
    private func storeWithThreeAccounts() throws -> (SessionStore, ScanGate) {
        let accounts = ["a", "b", "c"].map {
            AgentAccount(agent: .claude, displayName: $0, home: home($0))
        }
        for (index, account) in accounts.enumerated() {
            let root = account.home.appendingPathComponent("sessions", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let pid = 101 + index
            try JSONSerialization.data(withJSONObject: [
                "pid": pid, "sessionId": UUID().uuidString.lowercased(), "status": "busy",
                "startedAt": 1000, "cwd": projectURL.path, "procStart": "start",
            ] as [String: Any]).write(to: root.appendingPathComponent("\(pid).json"))
        }
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = accounts
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: accounts.map {
                .init(id: UUID(), title: $0.displayName, workingDirectory: projectURL.path,
                      pinnedConversationID: UUID(), accountID: $0.id)
            },
            sessionCounter: accounts.count
        )
        let store = makeStore(preferences, persistence: persistence)
        store.statusRootOverride = nil
        let gate = ScanGate()
        store.statusIsAlive = { pid in
            if pid == 103 { gate.pass() }
            return true
        }
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        store.watchClock.runsTimer = false
        store.startStatusWatching()
        XCTAssertEqual(store.statusWatcherAccountsForTesting.count, accounts.count)
        return (store, gate)
    }

    // MARK: - Two accounts claiming one pid

    /// A tab whose agent is running must keep its status when another account's registry holds
    /// a file a crashed `claude` left under the same, since recycled, pid.
    ///
    /// It lost it (2026-12-08, "On-Prem"): the merge kept whichever row came last out of an
    /// unordered dictionary, so the dead session's row replaced the live one's, the tab read as
    /// having no agent, and the phone refused to send to it. Both directions, because dictionary
    /// order makes either one alone a coin toss.
    func testAnotherAccountsLeakedFileDoesNotHideALiveAgent() async throws {
        for staleFirst in [true, false] {
            let (store, tab) = try storeWithTwoRowsOnOnePID(staleFirst: staleFirst)
            store.startStatusWatching()
            store.watchClock.fire()
            try await waitUntil(timeout: 10) { store.status(for: tab)?.activity == .busy }
        }
    }

    /// The same with the start-time check blind, which it is whenever liveness is faked or the
    /// kernel will not say: the newer process still wins.
    func testTheNewestOfTwoRowsOnOnePIDWinsTheMerge() async throws {
        for staleFirst in [true, false] {
            let (store, tab) = try storeWithTwoRowsOnOnePID(staleFirst: staleFirst)
            store.statusIsAlive = { _ in true }
            store.startStatusWatching()
            store.watchClock.fire()
            try await waitUntil(timeout: 10) { store.status(for: tab)?.activity == .busy }
        }
    }

    /// Two accounts with one tab each, and a status file in both homes for THIS process's pid:
    /// a genuine one for the returned tab, and one from a week before this process started.
    private func storeWithTwoRowsOnOnePID(staleFirst: Bool) throws -> (SessionStore, UUID) {
        // Fixed ids, so both directions hash the two accounts into the same order.
        let accounts = [
            AgentAccount(id: UUID(uuidString: "1895D9AC-71D1-4C9C-8439-ACCA0672E971")!,
                         agent: .claude, displayName: "a", home: home("pid-a")),
            AgentAccount(id: UUID(uuidString: "2FB0C4F6-5C38-4B52-9A0E-0E3A4C1D7B10")!,
                         agent: .claude, displayName: "b", home: home("pid-b")),
        ]
        let stale = accounts[staleFirst ? 0 : 1], live = accounts[staleFirst ? 1 : 0]
        let tab = UUID(), conversation = UUID()
        let now = Date().timeIntervalSince1970 * 1000

        func write(_ session: UUID, _ status: String, startedAt: Double, in account: AgentAccount) throws {
            let root = account.home.appendingPathComponent("sessions", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: [
                "pid": Int(getpid()), "sessionId": session.uuidString.lowercased(),
                "status": status, "startedAt": startedAt, "cwd": projectURL.path,
                "procStart": "start-\(startedAt)",
            ] as [String: Any]).write(to: root.appendingPathComponent("\(getpid()).json"))
        }
        try write(UUID(), "idle", startedAt: now - 7 * 24 * 3600 * 1000, in: stale)
        try write(conversation, "busy", startedAt: now, in: live)

        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = accounts
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: tab, title: "live", workingDirectory: projectURL.path,
                      pinnedConversationID: conversation, accountID: live.id),
                .init(id: UUID(), title: "other", workingDirectory: projectURL.path,
                      pinnedConversationID: UUID(), accountID: stale.id),
            ],
            sessionCounter: 2
        )
        let store = makeStore(preferences, persistence: persistence)
        // Each account's own home, which is under this suite's temp directory: the override
        // would put both accounts on one registry, where one pid can only have one file.
        store.statusRootOverride = nil
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        return (store, tab)
    }

    // MARK: - Removing an account out from under a live tab

    /// The invariant the tombstone exists for, driven through `SessionStore` rather than
    /// asserted on `PreferencesStore` alone. Everything else about removal is pinned at the
    /// preferences layer, where a moved key is invisible: it takes a store with a real tab,
    /// a real watcher and a real teardown to see it.
    ///
    /// Two things are asserted, and the second is the one a key-count cannot fake. A later
    /// lookup must find the SAME watcher rather than register a second one beside it on the
    /// shared `WatchClock`; and `closeSession` — which re-derives `instance(for:)` to decide
    /// what to tear down — must still be able to reach it. A key that moved leaves the
    /// original entry unmatchable for the rest of the run.
    func testRemovingAnAccountUnderALiveTabLeavesItsWatcherWhereItIs() throws {
        let (preferences, work) = configured(.claude)
        let spare = AgentAccount(agent: .claude, displayName: "Spare", home: home("spare"))
        preferences.preferences.accounts = [work, spare]
        let tab = UUID()
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: tab, title: "t", workingDirectory: projectURL.path,
                             pinnedConversationID: UUID(), accountID: work.id)],
            sessionCounter: 1
        )
        let store = makeStore(preferences, persistence: persistence)
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        store.startStatusWatching()
        let watcher = try XCTUnwrap(store.statusWatcherForTesting(account: work.id))

        preferences.markAccountRemoved(id: work.id)
        store.startStatusWatching()   // a later sweep re-derives every live tab's key

        XCTAssertEqual(store.statusWatcherAccountsForTesting, [work.id],
                       "the running tab keeps the identity it was launched with")
        XCTAssertTrue(store.statusWatcherForTesting(account: work.id) === watcher,
                      "the very watcher, not a second one polling beside it")

        store.closeSession(tab)
        XCTAssertTrue(store.statusWatcherAccountsForTesting.isEmpty,
                      "teardown has to reach the entry the tab actually keyed")
    }

    /// The same fact for a tab that stores NO account — every tab persisted before accounts
    /// existed — whose identity is the built-in one, and the direct regression test for the
    /// hole in the tombstone.
    ///
    /// `resolvedAccountID`'s nil branch used to filter tombstones, on the theory that it was a
    /// default. Removing the built-in account (which `canRemove` now allows) therefore answered
    /// nil for this tab and flipped its key off `builtIn.id` mid-run — while
    /// `home(ofAccount: nil, agent:)` names the very directory the tombstoned account does. The
    /// second sweep below then built a second `SessionStatusWatcher` on one home, and the close
    /// could no longer reach the first.
    func testRemovingTheBuiltInAccountUnderALegacyTabLeavesItsWatcherWhereItIs() throws {
        let builtIn = AgentAccount(
            agent: .claude, displayName: "Default", home: AgentID.claude.builtInHome
        )
        let other = AgentAccount(agent: .claude, displayName: "Other", home: home("other"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [builtIn, other]
        let tab = UUID()
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            // No `accountID` at all: a tab filed before the accounts feature shipped.
            sessions: [.init(id: tab, title: "legacy", workingDirectory: projectURL.path,
                             pinnedConversationID: UUID())],
            sessionCounter: 1
        )
        let store = makeStore(preferences, persistence: persistence)
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        store.startStatusWatching()
        XCTAssertEqual(store.statusWatcherAccountsForTesting, [builtIn.id],
                       "a tab storing no account is the built-in account's tab")

        preferences.markAccountRemoved(id: builtIn.id)
        store.startStatusWatching()

        XCTAssertEqual(store.statusWatcherAccountsForTesting, [builtIn.id],
                       "one home, one key — a nil key here would scan `~/.claude` twice")

        store.closeSession(tab)
        XCTAssertTrue(store.statusWatcherAccountsForTesting.isEmpty,
                      "and the entry the tab keyed is still the entry the close tears down")
    }

    /// Codex's half, and the sharper failure: two keys on one home are two `codex app-server`s
    /// on one `session_index.jsonl`, each seeing half the renames. `closeSession` re-derives
    /// the tab's instance to decide whose stack to stop, so a key that moved when the account
    /// was tombstoned leaks the app-server for the rest of the run.
    func testRemovingTheBuiltInAccountUnderALegacyCodexTabLeavesItsStackWhereItIs() async throws {
        let builtIn = AgentAccount(
            agent: .codex, displayName: "Default", home: AgentID.codex.builtInHome
        )
        let other = AgentAccount(agent: .codex, displayName: "Other", home: home("other-codex"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [builtIn, other]
        let tab = UUID()
        let persistence = StubPersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(id: tab, title: "legacy", workingDirectory: projectURL.path,
                             pinnedConversationID: UUID(), agent: .codex)],
            sessionCounter: 1
        )
        let store = makeStore(preferences, persistence: persistence)
        // Both hermetic guards are needed because this tab's account is the *built-in* one:
        // without the override `resumeRestoredCodex` would spawn a real `codex app-server`,
        // and without the index override its stack would tail the developer's own
        // `~/.codex/session_index.jsonl`.
        store.codexIndexURLOverride = temporaryRoot("codex-index.jsonl")
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport())),
            for: .codex, account: builtIn.id
        )
        XCTAssertTrue(store.restore(directoryExists: { _ in true }))
        await store.codexRestoreTask?.value
        XCTAssertEqual(store.codexStackCountForTesting, 1)

        preferences.markAccountRemoved(id: builtIn.id)
        XCTAssertEqual(store.codexStackCountForTesting, 1,
                       "removing an account builds nothing; it must not build a second stack")

        store.closeSession(tab)
        XCTAssertEqual(store.codexStackCountForTesting, 0,
                       "the app-server the tab was actually using is the one that stops")
    }

    /// And the binding is by variable, not by hope: the spawn environment names `CODEX_HOME`
    /// over whatever Flight Deck itself was launched with.
    func testTheTransportsSpawnEnvironmentOverridesTheInheritedHome() throws {
        let transport = CodexProcessTransport(home: URL(fileURLWithPath: "/tmp/codex-work"))
        let environment = try XCTUnwrap(transport.spawnEnvironment)
        XCTAssertEqual(environment["CODEX_HOME"], "/tmp/codex-work")
        // No longer nil without a home: every spawn needs the login-shell PATH repair, or an
        // app-server started from a Finder-launched app cannot exec codex at all. What a
        // home-less transport must still not carry is a CODEX_HOME.
        let homeless = try XCTUnwrap(CodexProcessTransport().spawnEnvironment)
        XCTAssertNil(homeless["CODEX_HOME"],
                     "no home means no CODEX_HOME override, whatever else the environment carries")
    }

    // MARK: - Fixtures

    /// Answers `thread/start` and accepts everything else, so a codex creation completes
    /// without a process. Same shape as `CodexLaunchFailureTests.ScriptedTransport`, which is
    /// private to that file.
    private final class ThreadStartingTransport: CodexTransport {
        var onLine: ((String) -> Void)?

        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"\#(UUID().uuidString)","path":"/r/t.jsonl"}}}"#)
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    private final class SpyReporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    /// Keeps every configuration it was handed — the environment is the assertion.
    private final class RecordingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? {
            configs.append(config)
            return nil
        }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    /// Restores a posed snapshot and discards every write, so nothing here reaches the
    /// developer's `sessions.json`.
    private final class StubPersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private var reporter = SpyReporter()
    /// `SessionStore.provider` is weak, so a provider held only by the store deallocates
    /// before it is ever asked for a surface — same retention trick as `CodexLaunchFailureTests`.
    private var retained: [RecordingProvider] = []
    private var roots: [URL] = []

    /// Every store gets the spy reporter, not only the tests that assert on it: the default
    /// is an `NSAlert`, and a refusal in any test here would otherwise put a real panel on
    /// the machine running the suite. The three observation overrides keep the watchers off
    /// the developer's real registry and hook-event log for the same reason —
    /// `hookEventDirectoryOverride` matters here because `startStatusWatching()` now also
    /// starts the one app-wide `HookEventWatcher`; without it, every test in this file that
    /// calls `startStatusWatching()` would tail the developer's actual
    /// `ClaudePluginLocation.eventDirectory`.
    private func makeStore(
        _ preferences: PreferencesStore,
        provider: SurfaceProvider? = nil,
        persistence: SessionPersisting? = nil
    ) -> SessionStore {
        let store = SessionStore(provider: provider, persistence: persistence, preferences: preferences)
        store.launchFailureReporter = reporter
        store.transcriptsRootOverride = temporaryRoot("projects")
        store.statusRootOverride = temporaryRoot("status")
        store.hookEventDirectoryOverride = temporaryRoot("hook-events")
        return store
    }

    /// One account for `agent`, homed in a directory that really exists — the home check is
    /// part of what is under test, so a fixture that skipped this would fail for the wrong
    /// reason.
    private func configured(_ agent: AgentID) -> (PreferencesStore, AgentAccount) {
        let account = AgentAccount(agent: agent, displayName: "Work", home: home("work"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = [account]
        return (preferences, account)
    }

    private func home(_ name: String) -> URL {
        let url = temporaryRoot(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func temporaryRoot(_ name: String) -> URL {
        let url = suite.appendingPathComponent(name, isDirectory: true)
        roots.append(url)
        return url
    }

    private lazy var suite = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("account-launch-\(UUID().uuidString)", isDirectory: true)

    private lazy var projectURL = home("project")

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: suite)
        retained.removeAll()
        roots.removeAll()
    }
}
