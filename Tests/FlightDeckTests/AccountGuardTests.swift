import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The account guard end to end on a store: an account's folder signed in as someone else is
/// noticed, said once, refused at launch and resume, shown on its tabs, and fixable five ways.
///
/// Homes are temporary directories, the keychain is `FakeCredentialKeychain`, and the vault's
/// saved copies are `InMemoryHostSecretStore`: nothing here reads or writes a real login.
@MainActor
final class AccountGuardTests: XCTestCase {
    // MARK: - Fixtures

    private final class NoticeSpy: Notifying {
        var notices: [(id: UUID, title: String, subtitle: String, body: String)] = []
        var withdrawn: [UUID] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) {
            notices.append((sessionID, title, subtitle, body))
        }
        func withdraw(sessionID: UUID) { withdrawn.append(sessionID) }
    }

    private final class SpyReporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    private final class RecordingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? {
            configs.append(config)
            return nil
        }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class StubPersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private let keychain = FakeCredentialKeychain()
    private let snapshots = InMemoryHostSecretStore()
    private let notices = NoticeSpy()
    private let reporter = SpyReporter()
    private var retained: [RecordingProvider] = []
    private lazy var suite = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("account-guard-\(UUID().uuidString)", isDirectory: true)
    private lazy var project = dir("project")

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: suite)
        retained.removeAll()
    }

    private func dir(_ name: String) -> URL {
        let url = suite.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Signs `home` in as `email` the way each agent's file says it, or out (`nil`).
    private func signIn(_ agent: AgentID, at home: URL, as email: String?, token: String = "t1") {
        let file: String, text: String
        switch agent {
        case .codex:
            file = "auth.json"
            text = email.map { FakeLogins.codexAuth(email: $0, refresh: token) } ?? "{}"
        case .grok:
            file = "auth.json"
            text = email.map { FakeLogins.grokAuth(email: $0, token: token) } ?? "{}"
        default:
            file = ".claude.json"
            text = email.map { FakeLogins.claudeJSON(email: $0) } ?? "{}"
        }
        try? Data(text.utf8).write(to: home.appendingPathComponent(file))
    }

    /// An account that is registered as `email` and whose folder says so.
    private func account(_ agent: AgentID = .codex, _ name: String = "Work", as email: String? = "a@x.com",
                         home: URL? = nil) -> AgentAccount {
        let home = home ?? dir("home-\(name)-\(agent.rawValue)")
        signIn(agent, at: home, as: email)
        let identity = email.map { AccountIdentity(email: $0) }
        return AgentAccount(agent: agent, displayName: name, home: home, cachedIdentity: identity, pinnedIdentity: identity)
    }

    private func preferences(_ accounts: [AgentAccount]) -> PreferencesStore {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accounts = accounts
        return preferences
    }

    private func makeStore(_ preferences: PreferencesStore, provider: SurfaceProvider? = nil,
                           persistence: SessionPersisting? = nil, vault: Bool = false,
                           liveness: @escaping @Sendable (AgentID, [String: Data]) -> LoginLiveness = LoginLivenessCheck.check)
        -> SessionStore {
        let store = SessionStore(provider: provider, persistence: persistence, preferences: preferences)
        store.launchFailureReporter = reporter
        store.notifier = notices
        store.transcriptsRootOverride = dir("projects")
        store.statusRootOverride = dir("status")
        store.hookEventDirectoryOverride = dir("hook-events")
        if vault {
            store.accountVault = AccountCredentialVault(
                io: SystemAccountCredentialIO(keychain: keychain, userName: "tester"),
                snapshots: snapshots, liveness: liveness)
            store.credentialWork = { $0() }
        }
        return store
    }

    private func recordingProvider() -> RecordingProvider {
        let provider = RecordingProvider()
        retained.append(provider)
        return provider
    }

    private func assign(_ preferences: PreferencesStore, _ agent: AgentID, to assignment: AccountAssignment) {
        preferences.preferences.storedProjectSettings = [
            project.path: ProjectSettings(accounts: [agent: assignment])
        ]
    }

    // MARK: - Detecting

    func testALoginThatIsNotThePinIsMismatchedAndAnnouncedOncePerOccurrence() {
        let work = account()
        let prefs = preferences([work])
        let store = makeStore(prefs)

        store.reconcileAccountIdentities()
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched)
        XCTAssertTrue(notices.notices.isEmpty)

        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)
        XCTAssertEqual(notices.notices.count, 1)
        guard let notice = notices.notices.first else { return }
        XCTAssertTrue(notice.title.contains("Work"))
        XCTAssertTrue(notice.body.contains("a@x.com"), "names what it was set up as")
        XCTAssertTrue(notice.body.contains("b@y.com"), "and what it holds now")
        XCTAssertEqual(notice.id, work.id, "one banner per account, however many tabs")

        // The same mismatch, ticked on again and again, is not said again.
        for _ in 0..<5 { store.reconcileAccountIdentities() }
        XCTAssertEqual(notices.notices.count, 1)

        // A different login in the same folder is a new occurrence.
        signIn(.codex, at: work.home, as: "c@z.com")
        store.reconcileAccountIdentities()
        XCTAssertEqual(notices.notices.count, 2)

        // And the right one coming back ends it, and takes the banner down.
        signIn(.codex, at: work.home, as: "a@x.com")
        store.reconcileAccountIdentities()
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched)
        XCTAssertTrue(notices.withdrawn.contains(work.id))
        XCTAssertEqual(notices.notices.count, 2)
    }

    func testASignedOutFolderIsNotAMismatchAndSaysNothing() {
        let work = account()
        let prefs = preferences([work])
        let store = makeStore(prefs)

        signIn(.codex, at: work.home, as: nil)
        store.reconcileAccountIdentities()

        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched)
        XCTAssertTrue(notices.notices.isEmpty)
        XCTAssertEqual(prefs.account(id: work.id)?.pinnedIdentity?.email, "a@x.com")
        // ...and it can launch: a sign-out must not lock the account.
        assign(prefs, .codex, to: .account(work.id))
        XCTAssertNotNil(try? store.accountResolver?.resolve(agent: .codex, project: project.path).get())
    }

    /// Found by the full suite: `AccountSwitchTests` names an account by an email that exists only in
    /// its fixture, and a launch that blanked the label because no file backed it broke every one.
    func testALaunchLeavesAnUnreadableLabelAloneButThePanesTimerBlanksIt() {
        var work = account(.claude, as: nil)
        work.cachedIdentity = AccountIdentity(email: "a@x.com")
        work.pinnedIdentity = work.cachedIdentity
        let prefs = preferences([work])
        let store = makeStore(prefs)

        store.newSession(in: project, account: work.id)
        XCTAssertEqual(prefs.account(id: work.id)?.cachedIdentity?.email, "a@x.com", "a launch only guards")
        store.reconcileAccountIdentities([work.id])
        XCTAssertEqual(prefs.account(id: work.id)?.cachedIdentity?.email, "a@x.com")

        store.reconcileAccountIdentities([work.id], throttled: true, relabel: true)
        XCTAssertNil(prefs.account(id: work.id)?.cachedIdentity, "the pane's timer keeps its old behaviour")
        XCTAssertEqual(prefs.account(id: work.id)?.pinnedIdentity?.email, "a@x.com")
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched)
    }

    func testReconcilingOnlyLooksAtTheAccountsItIsGiven() {
        let one = account(.codex, "One"), two = account(.codex, "Two", as: "t@x.com")
        let prefs = preferences([one, two])
        let store = makeStore(prefs)
        signIn(.codex, at: one.home, as: "b@y.com")
        signIn(.codex, at: two.home, as: "c@y.com")

        store.reconcileAccountIdentities([two.id])

        XCTAssertFalse(prefs.account(id: one.id)!.isMismatched)
        XCTAssertTrue(prefs.account(id: two.id)!.isMismatched)
    }

    /// A `/login` typed in a tab is caught within the turn it was typed in.
    func testAFinishedTurnRereadsTheTabsAccount() throws {
        let work = account(.claude)
        let prefs = preferences([work])
        let store = makeStore(prefs)
        let session = store.newSession(in: project)
        signIn(.claude, at: work.home, as: "b@y.com")

        store.reconcileAccountsOfFinishedTurns([
            StatusTransition(id: session.id, old: SessionStatus(activity: .idle), new: SessionStatus(activity: .idle))
        ])
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched, "an idle tab ending nothing looks at nothing")

        store.reconcileAccountsOfFinishedTurns([
            StatusTransition(id: session.id, old: SessionStatus(activity: .busy), new: SessionStatus(activity: .idle))
        ])
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)
        XCTAssertEqual(notices.notices.count, 1)
    }

    func testWhichTransitionsEndATurn() {
        let busy = SessionStatus(activity: .busy), idle = SessionStatus(activity: .idle)
        let waiting = SessionStatus(activity: .waiting)
        XCTAssertTrue(AccountGuardPolicy.turnEnded(old: busy, new: idle))
        XCTAssertTrue(AccountGuardPolicy.turnEnded(old: busy, new: waiting))
        XCTAssertTrue(AccountGuardPolicy.turnEnded(old: busy, new: nil), "the agent exiting is the end of its turn")
        XCTAssertFalse(AccountGuardPolicy.turnEnded(old: idle, new: busy))
        XCTAssertFalse(AccountGuardPolicy.turnEnded(old: idle, new: idle))
        XCTAssertFalse(AccountGuardPolicy.turnEnded(old: nil, new: idle))
    }

    // MARK: - Pools and routing

    func testAPoolSkipsAMismatchedMemberWhenLeasing() throws {
        let first = account(.claude, "First"), second = account(.claude, "Second", as: "s@x.com")
        let prefs = preferences([])
        prefs.preferences.accountList = AccountList(entries: [
            .pool(AccountPool(id: "team", label: "Team", agent: .claude, members: [first, second]))
        ])
        assign(prefs, .claude, to: .pool("team"))
        let ledger = CapacityLedger(now: { Date() })
        let store = makeStore(prefs)
        store.accountResolver = AccountResolver(preferences: prefs, ledger: ledger)
        signIn(.claude, at: first.home, as: "b@y.com")
        store.reconcileAccountIdentities()
        ledger.configure(pools: prefs.effectivePools,
                         accounts: prefs.preferences.accounts.map(CapacityPreferences.accountRef))

        XCTAssertEqual(prefs.effectivePools.first { $0.id == "team" }?.accounts, [second.id],
                       "a mismatched account is in no pool Flight Control leases from")
        let resolution = try XCTUnwrap(store.accountResolver?.resolve(agent: .claude, project: project.path).get())
        XCTAssertEqual(resolution.account?.id, second.id)
        XCTAssertEqual(resolution.lease?.account.id, second.id)
    }

    func testAPoolWithEveryMemberMismatchedIsRefusedAsMismatchedNotAsMissing() {
        let only = account(.claude, "Only")
        let prefs = preferences([])
        prefs.preferences.accountList = AccountList(entries: [
            .pool(AccountPool(id: "team", label: "Team", agent: .claude, members: [only]))
        ])
        assign(prefs, .claude, to: .pool("team"))
        let store = makeStore(prefs)
        signIn(.claude, at: only.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        guard case .failure(.accountMismatched(let blocked))? = store.accountResolver?.resolve(agent: .claude, project: project.path)
        else { return XCTFail("expected a mismatch refusal") }
        XCTAssertEqual(blocked.id, only.id)
    }

    func testAnAssignmentToAMismatchedAccountIsRefused() {
        let work = account(.claude), other = account(.claude, "Other", as: "o@x.com")
        let prefs = preferences([work, other])
        assign(prefs, .claude, to: .account(work.id))
        let store = makeStore(prefs)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        guard case .failure(.accountMismatched(let blocked))? = store.accountResolver?.resolve(agent: .claude, project: project.path)
        else { return XCTFail("a project that names a login must never run as another") }
        XCTAssertEqual(blocked.id, work.id)
        // Nor is the next account quietly used in its place when nothing is assigned.
        prefs.preferences.storedProjectSettings = [:]
        guard case .failure(.accountMismatched)? = store.accountResolver?.resolve(agent: .claude, project: project.path)
        else { return XCTFail("the topmost account is one login, not 'whichever works'") }
    }

    func testTheSwitchPickerNeitherNamesNorAcceptsAMismatchedAccount() throws {
        let work = account(.claude), other = account(.claude, "Other", as: "o@x.com")
        let prefs = preferences([work, other])
        let store = makeStore(prefs)
        signIn(.claude, at: other.home, as: "b@y.com")
        store.reconcileAccountIdentities()
        let resolver = try XCTUnwrap(store.accountResolver)

        let choices = resolver.choices(agent: .claude, project: project.path, current: work)
        XCTAssertEqual(choices.accounts.map(\.id), [work.id.uuidString], "only the tab's own account, none to move to")
        guard case .refuse(let message) = resolver.switchDecision(agent: .claude, project: project.path,
                                                                  current: work, target: "Other")
        else { return XCTFail("expected a refusal") }
        XCTAssertTrue(message.contains("b@y.com"))
    }

    // MARK: - The launch guard

    func testANewTabOnAMismatchedAccountIsRefusedAndTheSheetOpens() {
        let work = account(.claude)
        let prefs = preferences([work])
        assign(prefs, .claude, to: .account(work.id))
        let store = makeStore(prefs)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        store.newSession(in: project)

        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty, "no tab runs as somebody else")
        XCTAssertEqual(store.accountGuardRequest?.account, work.id)
        XCTAssertEqual(store.accountGuardRequest?.context, .launchRefused(project: project.path))
        XCTAssertTrue(reporter.reported.isEmpty, "the sheet, not the OK alert")
    }

    func testCreateSessionReturnsTheMismatchAndOpensTheSheet() async {
        let work = account(.codex)
        let prefs = preferences([work])
        assign(prefs, .codex, to: .account(work.id))
        let store = makeStore(prefs)
        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let result = await store.createSession(agent: .codex, in: project.path)

        guard case .failure(.accountMismatched(let blocked)) = result else { return XCTFail("expected a mismatch") }
        XCTAssertEqual(blocked.id, work.id)
        XCTAssertEqual(store.accountGuardRequest?.account, work.id)
        XCTAssertEqual(store.codexServerRequestsForTesting, 0, "nothing codex is touched for a refused login")
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty)
    }

    /// The dropdown names the account outright and skips the resolver: still refused.
    func testAnAccountNamedByTheDropdownIsRefusedToo() {
        let work = account(.claude), other = account(.claude, "Other", as: "o@x.com")
        let prefs = preferences([other, work])
        let store = makeStore(prefs)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        store.newSession(in: project, account: work.id)

        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty)
        XCTAssertEqual(store.accountGuardRequest?.account, work.id)
    }

    /// The launch looks at the folder first, so a `/login` nobody has ticked on yet still stops it.
    func testALaunchRereadsTheFolderBeforeTrustingThePin() {
        let work = account(.claude)
        let prefs = preferences([work])
        let store = makeStore(prefs)
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched, "stored state still says fine")
        signIn(.claude, at: work.home, as: "b@y.com")

        store.newSession(in: project)

        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty)
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)
        XCTAssertEqual(notices.notices.count, 1, "caught at the launch, and said once")
    }

    func testAFolderFixedOutsideFlightDeckLaunchesAtOnce() {
        let work = account(.claude)
        let prefs = preferences([work])
        let store = makeStore(prefs)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)

        signIn(.claude, at: work.home, as: "a@x.com")
        let session = store.newSession(in: project)

        XCTAssertEqual(session.accountID, work.id)
        XCTAssertNil(store.accountGuardRequest)
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched)
    }

    func testRunningTabsAreNotInterruptedAndAreBadged() {
        let work = account(.claude), other = account(.claude, "Other", as: "o@x.com")
        let prefs = preferences([work, other])
        let store = makeStore(prefs)
        let onWork = store.newSession(in: project, account: work.id)
        let onOther = store.newSession(in: project, account: other.id)

        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        XCTAssertEqual(Set(store.repos.flatMap(\.sessions).map(\.id)), [onWork.id, onOther.id], "nothing is closed")
        XCTAssertEqual(store.loginMismatchedSessionIDs, [onWork.id], "a badge on every tab on that account, and no other")
        XCTAssertEqual(store.mismatchedAccount(forSession: onWork.id)?.id, work.id)
        XCTAssertNil(store.mismatchedAccount(forSession: onOther.id))
    }

    func testNothingIsBadgedWhileNothingIsMismatched() {
        let store = makeStore(preferences([account(.claude)]))
        store.newSession(in: project)
        XCTAssertTrue(store.loginMismatchedSessionIDs.isEmpty)
    }

    /// A restored tab on it is rebuilt but not resumed; one on a good account still is.
    func testARestoredTabOnAMismatchedAccountIsNotResumedAndTheSheetSaysWhy() {
        let bad = account(.claude, "Bad"), good = account(.claude, "Good", as: "g@x.com")
        let prefs = preferences([bad, good])
        let provider = recordingProvider()
        let persistence = StubPersistence()
        let badTab = UUID(), goodTab = UUID()
        persistence.stored = SessionSnapshot(
            sessions: [
                .init(id: badTab, title: "bad", workingDirectory: project.path, pinnedConversationID: UUID(), accountID: bad.id),
                .init(id: goodTab, title: "good", workingDirectory: project.path, pinnedConversationID: UUID(), accountID: good.id),
            ],
            sessionCounter: 2)
        let store = makeStore(prefs, provider: provider, persistence: persistence)
        signIn(.claude, at: bad.home, as: "b@y.com")

        XCTAssertTrue(store.restore(directoryExists: { _ in true }))

        XCTAssertEqual(store.repos.flatMap(\.sessions).map(\.id).sorted { $0.uuidString < $1.uuidString },
                       [badTab, goodTab].sorted { $0.uuidString < $1.uuidString }, "both tabs are still there")
        let bad1 = provider.configs.first { $0.environmentVariables["CLAUDE_CONFIG_DIR"] == bad.home.path }
        let good1 = provider.configs.first { $0.environmentVariables["CLAUDE_CONFIG_DIR"] == good.home.path }
        XCTAssertEqual(bad1?.initialInput, "", "nothing is typed into a tab that would run as someone else")
        XCTAssertEqual(good1?.initialInput?.isEmpty, false, "the control: a good account's tab still resumes")
        XCTAssertEqual(store.accountGuardRequest?.account, bad.id)
        XCTAssertEqual(store.accountGuardRequest?.context, .resumeRefused)
        XCTAssertEqual(store.loginMismatchedSessionIDs, [badTab])
    }

    func testTheLaunchRefusalNamesBothLoginsForAHeadlessCaller() {
        var work = account(.codex)
        work.observedIdentity = AccountIdentity(email: "b@y.com")
        let text = AgentLaunchError.accountMismatched(work).errorDescription ?? ""
        XCTAssertTrue(text.contains("a@x.com") && text.contains("b@y.com") && text.contains("Work"), text)
    }

    // MARK: - Snapshots through the store

    func testAVerifiedLoginIsSavedAndKeptCurrentButNeverOverAMismatch() throws {
        let work = account(.codex)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true)

        store.reconcileAccountIdentities()
        let first = try XCTUnwrap(store.accountVault?.snapshot(of: work.id))
        XCTAssertEqual(first.login, "a@x.com")

        // A refresh rewrites the tokens under the same login.
        signIn(.codex, at: work.home, as: "a@x.com", token: "rotated")
        store.reconcileAccountIdentities()
        let second = try XCTUnwrap(store.accountVault?.snapshot(of: work.id))
        XCTAssertNotEqual(first.entries, second.entries, "re-snapshotted when the bytes changed")

        // Somebody else logs in: detected, and the good copy is untouched.
        signIn(.codex, at: work.home, as: "b@y.com", token: "intruder")
        store.reconcileAccountIdentities()
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)
        XCTAssertEqual(store.accountVault?.snapshot(of: work.id), second)
    }

    func testTheTimersSnapshotCheckIsThrottledButALaunchIsNot() throws {
        let work = account(.codex)
        var clock = Date(timeIntervalSince1970: 1_000)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true)
        store.now = { clock }

        store.reconcileAccountIdentities(throttled: true)
        let first = try XCTUnwrap(store.accountVault?.snapshot(of: work.id))
        signIn(.codex, at: work.home, as: "a@x.com", token: "rotated")
        clock.addTimeInterval(2)
        store.reconcileAccountIdentities(throttled: true)
        XCTAssertEqual(store.accountVault?.snapshot(of: work.id), first, "two seconds on, the timer does not look")
        clock.addTimeInterval(40)
        store.reconcileAccountIdentities(throttled: true)
        XCTAssertNotEqual(store.accountVault?.snapshot(of: work.id), first)
    }

    func testAStoreWithNoVaultNeverTouchesALogin() {
        let work = account(.codex)
        let store = makeStore(preferences([work]))
        XCTAssertNil(store.accountVault, "only the app installs one")
        store.reconcileAccountIdentities()
        XCTAssertTrue(keychain.services.isEmpty)
    }

    // MARK: - The five fixes

    /// Sets up a vault-backed store whose "Work" account has been saved as a@x.com and then
    /// logged over as b@y.com.
    private func mismatchedWithASavedLogin(_ agent: AgentID = .codex, liveness: @escaping @Sendable (AgentID, [String: Data]) -> LoginLiveness = LoginLivenessCheck.check)
        -> (SessionStore, PreferencesStore, AgentAccount) {
        let work = account(agent)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true, liveness: liveness)
        store.reconcileAccountIdentities()
        signIn(agent, at: work.home, as: "b@y.com", token: "intruder")
        store.reconcileAccountIdentities()
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)
        return (store, prefs, work)
    }

    func testRestoreFixPutsTheLoginBackAndClearsTheMismatch() async {
        let (store, prefs, work) = mismatchedWithASavedLogin()

        let result = await store.restorePreviousLogin(accountID: work.id)

        XCTAssertTrue(result.ok, result.message)
        XCTAssertFalse(prefs.account(id: work.id)!.isMismatched)
        XCTAssertEqual(AccountDirectory.identity(atHome: work.home, agent: .codex)?.email, "a@x.com")
        XCTAssertTrue(notices.withdrawn.contains(work.id))
        XCTAssertFalse(result.suggestsSignIn)
    }

    func testRestoreFixWithADeadTokenSaysSoAndOffersTheSignIn() async {
        let (store, _, work) = mismatchedWithASavedLogin(liveness: { _, _ in .dead("its refresh token was rotated") })

        let result = await store.restorePreviousLogin(accountID: work.id)

        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.suggestsSignIn, "falls back to signing back in")
        XCTAssertTrue(result.message.contains("rotated"), result.message)
    }

    func testRestoreFixWithNoSavedCopyFallsBackToTheSignIn() async {
        let work = account(.codex)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true)
        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()   // first seen already mismatched: nothing was ever saved as a

        let result = await store.restorePreviousLogin(accountID: work.id)

        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.suggestsSignIn)
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched, "nothing was changed")
    }

    func testKeepFixRegistersTheNewLoginAndPutsTheOldOneBack() async throws {
        let (store, prefs, work) = mismatchedWithASavedLogin()

        let result = await store.keepLoginAsNewAccount(accountID: work.id, name: "Bee")

        XCTAssertTrue(result.ok, result.message)
        let original = try XCTUnwrap(prefs.account(id: work.id))
        XCTAssertFalse(original.isMismatched)
        XCTAssertEqual(AccountDirectory.identity(atHome: original.home, agent: .codex)?.email, "a@x.com")
        let created = try XCTUnwrap(prefs.preferences.accounts(for: .codex).first { $0.id != work.id })
        XCTAssertEqual(created.displayName, "Bee")
        XCTAssertEqual(created.pinnedIdentity?.email, "b@y.com")
        XCTAssertEqual(created.home.deletingLastPathComponent().path, work.home.deletingLastPathComponent().path,
                       "a sibling folder")
        XCTAssertNotEqual(created.home, work.home)
        XCTAssertEqual(AccountDirectory.identity(atHome: created.home, agent: .codex)?.email, "b@y.com")
        XCTAssertFalse(created.isMismatched)
        // Credentials only: the new folder holds nothing but the login file.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: created.home.path), ["auth.json"])
        // Both are saved under their own pins now.
        XCTAssertEqual(store.accountVault?.snapshot(of: created.id)?.login, "b@y.com")
        XCTAssertEqual(store.accountVault?.snapshot(of: work.id)?.login, "a@x.com")
    }

    func testKeepFixWithNoSavedCopyMovesNothing() async {
        let work = account(.codex)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true)
        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let result = await store.keepLoginAsNewAccount(accountID: work.id, name: "Bee")

        XCTAssertFalse(result.ok)
        XCTAssertEqual(prefs.preferences.accounts(for: .codex).count, 1, "no half-made account")
        XCTAssertTrue(prefs.account(id: work.id)!.isMismatched)
    }

    func testAcceptFixRepinsRenamesAndSavesTheNewLogin() throws {
        let (store, prefs, work) = mismatchedWithASavedLogin()

        let result = store.acceptObservedLogin(accountID: work.id, name: "Bee's")

        XCTAssertTrue(result.ok)
        let accepted = try XCTUnwrap(prefs.account(id: work.id))
        XCTAssertEqual(accepted.pinnedIdentity?.email, "b@y.com")
        XCTAssertEqual(accepted.displayName, "Bee's")
        XCTAssertFalse(accepted.isMismatched)
        XCTAssertEqual(store.accountVault?.snapshot(of: work.id)?.login, "b@y.com", "saved under the new pin")
        XCTAssertTrue(notices.withdrawn.contains(work.id))
    }

    func testAcceptWithABlankNameKeepsTheName() throws {
        let (store, prefs, work) = mismatchedWithASavedLogin()
        _ = store.acceptObservedLogin(accountID: work.id, name: "   ")
        XCTAssertEqual(prefs.account(id: work.id)?.displayName, "Work")
    }

    func testSignBackInOpensALoginTabForClaudeWithTheAddressFilledIn() {
        let work = account(.claude)
        let prefs = preferences([work])
        let provider = recordingProvider()
        let store = makeStore(prefs, provider: provider)
        store.newSession(in: project, account: work.id)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()
        provider.configs.removeAll()

        let result = store.signBackIn(accountID: work.id)

        XCTAssertTrue(result.ok)
        XCTAssertEqual(provider.configs.last?.initialInput, "claude auth login --email 'a@x.com'\n")
        XCTAssertEqual(provider.configs.last?.environmentVariables["CLAUDE_CONFIG_DIR"], work.home.path,
                       "in the account's own folder")
        store.accountLoginWatchers.values.forEach { $0.cancel() }
    }

    func testSignBackInForCodexIsThePlainLoginAndTheSheetSaysTheAddress() {
        let work = account(.codex)
        let prefs = preferences([work])
        let provider = recordingProvider()
        let store = makeStore(prefs, provider: provider)
        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let result = store.signBackIn(accountID: work.id)

        XCTAssertEqual(provider.configs.last?.initialInput, "codex login\n", "codex login takes no address")
        XCTAssertTrue(result.message.contains("a@x.com"), "so the sheet says which one to choose")
        store.accountLoginWatchers.values.forEach { $0.cancel() }
    }

    func testUseAnotherAccountOpensTheSwitchPickerForTheTab() async {
        let work = account(.claude), other = account(.claude, "Other", as: "o@x.com")
        let prefs = preferences([work, other])
        let store = makeStore(prefs)
        let session = store.newSession(in: project, account: work.id)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let result = await store.perform(.useAnother, accountID: work.id, session: session.id, project: nil)

        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(store.accountPickRequest?.session, session.id)
    }

    func testStartOnAnotherAccountLaunchesTheRefusedTabThere() async {
        let work = account(.claude), other = account(.claude, "Other", as: "o@x.com")
        let prefs = preferences([work, other])
        assign(prefs, .claude, to: .account(work.id))
        let store = makeStore(prefs)
        signIn(.claude, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let result = await store.perform(.startOn(other.id), accountID: work.id, session: nil, project: project.path)

        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(store.repos.flatMap(\.sessions).first?.accountID, other.id)
    }

    // MARK: - The sheet's model

    func testTheModelOffersRestoreOnlyWhereACopyExists() async throws {
        let (store, _, work) = mismatchedWithASavedLogin()
        let model = try await XCTUnwrapAsync(await store.accountGuardModel(accountID: work.id, session: nil, context: .settings))

        XCTAssertEqual(model.expected, "a@x.com")
        XCTAssertEqual(model.found, "b@y.com")
        XCTAssertTrue(model.restore.isAvailable)
        XCTAssertTrue(model.keepAsNew.isAvailable)
        XCTAssertEqual(AccountGuardContent.found(model), "b@y.com")
    }

    func testTheModelSaysWhyThereIsNothingToRestore() async throws {
        let work = account(.codex)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true)
        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let model = try await XCTUnwrapAsync(await store.accountGuardModel(accountID: work.id, session: nil, context: nil))
        XCTAssertFalse(model.restore.isAvailable)
        XCTAssertTrue(model.restore.reason?.contains("a@x.com") == true, model.restore.reason ?? "")
    }

    func testTheModelSaysWhenTheAgentKeepsItsLoginWhereWeCannotSaveIt() async throws {
        let work = account(.codex)
        let prefs = preferences([work])
        let store = makeStore(prefs, vault: true)
        try Data("cli_auth_credentials_store = \"keyring\"\n".utf8).write(to: work.home.appendingPathComponent("config.toml"))
        signIn(.codex, at: work.home, as: "b@y.com")
        store.reconcileAccountIdentities()

        let model = try await XCTUnwrapAsync(await store.accountGuardModel(accountID: work.id, session: nil, context: nil))
        XCTAssertTrue(model.restore.reason?.contains("keyring") == true)
        XCTAssertTrue(model.keepAsNew.reason?.contains("keyring") == true)
    }

    func testTheModelOffersTheAgentsOtherAccountsForARefusedLaunchButNotForATab() async throws {
        let work = account(.codex), other = account(.codex, "Other", as: "o@x.com"), bad = account(.codex, "Bad", as: "z@x.com")
        let prefs = preferences([work, other, bad])
        let store = makeStore(prefs)
        signIn(.codex, at: work.home, as: "b@y.com")
        signIn(.codex, at: bad.home, as: "q@y.com")
        store.reconcileAccountIdentities()

        let launch = try await XCTUnwrapAsync(await store.accountGuardModel(accountID: work.id, session: nil, context: .launchRefused(project: "/p")))
        XCTAssertEqual(launch.alternatives.map(\.name), ["Other"], "never another mismatched account")
        XCTAssertTrue(launch.canUseAnother)
        let tab = UUID()
        let forTab = try await XCTUnwrapAsync(await store.accountGuardModel(accountID: work.id, session: tab, context: nil))
        XCTAssertTrue(forTab.alternatives.isEmpty)
        XCTAssertEqual(forTab.session, tab)
        XCTAssertTrue(forTab.canUseAnother, "the picker")
    }

    func testAnAccountThatIsNotMismatchedHasNoModel() async {
        let work = account(.codex)
        let store = makeStore(preferences([work]))
        let model = await store.accountGuardModel(accountID: work.id, session: nil, context: nil)
        XCTAssertNil(model)
    }

    func testTheLeadSaysWhatWasAndWasNotDone() {
        XCTAssertTrue(SessionStore.guardLead(context: .launchRefused(project: nil), found: "b@y.com").contains("Nothing was started"))
        XCTAssertTrue(SessionStore.guardLead(context: .resumeRefused, found: "b@y.com").contains("not resumed"))
        XCTAssertTrue(SessionStore.guardLead(context: .settings, found: "b@y.com").contains("not interrupted"))
    }

    func testOnlyClaudeIsToldTheAddress() {
        XCTAssertTrue(SessionStore.signBackInNote(agent: .claude, expected: "a@x.com").contains("filled in"))
        XCTAssertTrue(SessionStore.signBackInNote(agent: .codex, expected: "a@x.com").contains("choose a@x.com"))
        XCTAssertTrue(SessionStore.signBackInNote(agent: .grok, expected: "a@x.com").contains("cannot be told"))
    }

    // MARK: - Login hints per CLI

    func testLoginInvocationHintsAreClaudeOnly() throws {
        let store = makeStore(preferences([]))
        let any = account(.claude)
        XCTAssertEqual(store.adapter(for: .claude, account: nil).loginInvocation(for: any, expecting: "a@x.com"),
                       LoginInvocation(command: "claude auth login --email 'a@x.com'", inject: nil))
        XCTAssertEqual(store.adapter(for: .claude, account: nil).loginInvocation(for: any, expecting: "o'b@x.com").command,
                       "claude auth login --email 'o'\\''b@x.com'", "an apostrophe cannot end the quote")
        XCTAssertEqual(store.adapter(for: .claude, account: nil).loginInvocation(for: any, expecting: nil),
                       LoginInvocation(command: "claude", inject: "/login"), "no address, the plain sign-in")
        XCTAssertEqual(store.adapter(for: .codex, account: nil).loginInvocation(for: any, expecting: "a@x.com").command, "codex login")
        XCTAssertEqual(store.adapter(for: .grok, account: nil).loginInvocation(for: any, expecting: "a@x.com").command, "grok login")
    }

    // MARK: - Naming a sibling home

    func testTheNewHomeIsASiblingNamedForTheLoginAndNeverACollision() {
        let account = AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/h/.claude-radify"))
        var taken: Set<String> = []
        let first = AccountGuardPolicy.siblingHome(of: account, login: "Dana.O'Neil+x@Example.com") { taken.contains($0.path) }
        XCTAssertEqual(first.path, "/h/.claude-radify-dana-o-neil-x")
        taken.insert(first.path)
        XCTAssertEqual(AccountGuardPolicy.siblingHome(of: account, login: "Dana.O'Neil+x@Example.com") { taken.contains($0.path) }.path,
                       "/h/.claude-radify-dana-o-neil-x-2")
        XCTAssertEqual(AccountGuardPolicy.siblingHome(of: account, login: "@@@") { _ in false }.path, "/h/.claude-radify-login")
    }

    // MARK: - Wording

    func testTheNoticeNamesBothLoginsAndTheAccount() {
        var work = account(.codex)
        work.observedIdentity = AccountIdentity(email: "b@y.com")
        let notice = AccountGuardPolicy.notice(for: work)
        XCTAssertTrue(notice.title.contains("Work"))
        XCTAssertEqual(notice.subtitle, "Codex")
        XCTAssertTrue(notice.body.contains("a@x.com") && notice.body.contains("b@y.com"))
        XCTAssertTrue(notice.body.contains("not interrupted") || notice.body.contains("untouched"))
    }
}

/// `XCTUnwrap` for an `async` expression.
@MainActor
private func XCTUnwrapAsync<T>(_ expression: @autoclosure () async throws -> T?, file: StaticString = #filePath,
                               line: UInt = #line) async throws -> T {
    let value = try await expression()
    return try XCTUnwrap(value, file: file, line: line)
}
