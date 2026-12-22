import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// `/switch-account`: a manual, live-tab trigger for the move smart sleep already makes at a
/// thaw (`SleepLeaseRolloverTests`). Covers naming (which account or pool a typed target means),
/// the refusals, the move itself through the store, and the control-socket and CLI plumbing.
@MainActor
final class AccountSwitchTests: XCTestCase {
    // MARK: Fixture

    fileprivate final class Daemons: DaemonControlling {
        var terminated: [UUID] = []
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { 99_999_999 }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) { terminated.append(id) }
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }

    fileprivate final class Notices: Notifying {
        var posted: [(id: UUID, title: String, body: String)] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) { posted.append((sessionID, title, body)) }
        func withdraw(sessionID: UUID) {}
    }

    fileprivate final class Provider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { configs.append(config); return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    fileprivate final class Reporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    /// A claude screen: rule, composer row, rule.
    private final class Composer: TextInjecting {
        var row: String
        var pasted: [String] = []
        init(_ row: String) { self.row = row }
        func sendText(_ text: String) { pasted.append(text) }
        func sendReturn() {}
        func sendKillLine() {}
        func sendYank() {}
        func sendArrowDown() {}
        func sendArrowUp() {}
        func sendTab() {}
        var escapes = 0
        func sendEscape() { escapes += 1 }
        func sendCharacterKey(_ character: Character) {}
        func sendControlKey(_ letter: Character) {}
        func readViewport() -> String? {
            let rule = String(repeating: "─", count: 40)
            return [rule, row, rule, "  ? for shortcuts"].joined(separator: "\n")
        }
    }

    /// What grok draws under a prompt its hook blocked (`GrokScreen.hookBlockedCardDiscardKey`),
    /// or a bare composer once it is gone. `digitDiscards` models a grok where the digit alone
    /// discards, so a following Return would go to the composer.
    private final class GrokBlockedCard: TextInjecting {
        var showsCard: Bool
        let digitDiscards: Bool
        private(set) var keys: [Character] = []
        private(set) var returns = 0
        private(set) var reads = 0
        init(showsCard: Bool, digitDiscards: Bool = false) { self.showsCard = showsCard; self.digitDiscards = digitDiscards }
        func sendText(_ text: String) {}
        func sendReturn() { returns += 1; showsCard = false }
        func sendKillLine() {}
        func sendYank() {}
        func sendArrowDown() {}
        func sendArrowUp() {}
        func sendTab() {}
        func sendEscape() {}
        func sendCharacterKey(_ character: Character) { keys.append(character); if digitDiscards { showsCard = false } }
        func sendControlKey(_ letter: Character) {}
        func readViewport() -> String? {
            reads += 1
            return showsCard
                ? ["  ┃ /switch-account work@example.com", "  ┃", "  ┃ 1 Edit", "  ┃ 2 Resend", "  ┃ 3 Discard"].joined(separator: "\n")
                : "╭──────╮\n│ ❯    │\n╰──────╯"
        }
    }

    /// Asleep, and a waker that cannot wake it: the display a Mac has overnight.
    private final class SleepingDisplay: DisplayInspecting, @unchecked Sendable { var isDrawable = false }
    private final class UnwakeableDisplay: DisplayWaking, @unchecked Sendable {
        private(set) var calls = 0
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool { calls += 1; return false }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool { calls += 1; return false }
    }

    private var suite: URL!
    private var retained: [AnyObject] = []

    override func setUpWithError() throws {
        suite = FileManager.default.temporaryDirectory.appendingPathComponent("account-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: suite, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: suite)
        retained.removeAll()
    }

    private func dir(_ name: String) -> URL {
        let url = suite.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct Rig {
        let store: SessionStore
        let preferences: PreferencesStore
        let ledger: CapacityLedger
        let resolver: AccountResolver
        let first: AgentAccount
        let second: AgentAccount
        let third: AgentAccount
        let solo: AgentAccount
        let daemons: Daemons
        let notices: Notices
        let provider: Provider
        let tab: Session
        let project: URL
        /// A folder that assigns nothing, so nothing restricts a switch made from it.
        let loose: URL
    }

    /// Pool "Team" (First, Second, Third) assigned to the project, an unpooled "Solo", a removed
    /// "Gone" and another agent's "Codexy". The tab runs on First and is idle.
    private func rig(agent: AgentID = .claude) -> Rig {
        let first = AgentAccount(agent: agent, displayName: "First", home: dir("first"),
                                 cachedIdentity: AccountIdentity(email: "first@example.com"))
        let second = AgentAccount(agent: agent, displayName: "Second", home: dir("second"),
                                  cachedIdentity: AccountIdentity(email: "Second@Example.com"))
        let third = AgentAccount(agent: agent, displayName: "Third", home: dir("third"))
        let solo = AgentAccount(agent: agent, displayName: "Solo", home: dir("solo"),
                                cachedIdentity: AccountIdentity(email: "solo@example.com"))
        let gone = AgentAccount(agent: agent, displayName: "Gone", home: dir("gone"),
                                cachedIdentity: AccountIdentity(email: "gone@example.com"), removedAt: Date())
        let other = AgentAccount(agent: .codex, displayName: "Codexy", home: dir("codexy"),
                                 cachedIdentity: AccountIdentity(email: "codex@example.com"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [
            .pool(AccountPool(id: "team", label: "Team", agent: agent, members: [first, second, third])),
            .account(solo), .account(gone), .account(other),
        ])
        let project = dir("project")
        preferences.preferences.storedProjectSettings = [project.path: ProjectSettings(accounts: [agent: .pool("team")])]
        let fixed = Date()
        let ledger = CapacityLedger(now: { fixed })
        ledger.configure(pools: preferences.effectivePools,
                         accounts: preferences.preferences.accounts.map(CapacityPreferences.accountRef))
        let daemons = Daemons(), notices = Notices(), provider = Provider()
        retained.append(provider)
        let store = SessionStore(provider: provider, persistence: nil, preferences: preferences, daemonControl: daemons)
        store.sleepProbeQueue = nil   // probe inline, so one `tick()` freezes
        store.launchFailureReporter = Reporter()
        store.statusRootOverride = dir("status")
        store.hookEventDirectoryOverride = dir("hooks")
        let resolver = AccountResolver(preferences: preferences, ledger: ledger)
        store.accountResolver = resolver
        store.notifier = notices
        store.accountSwitchDelay = .zero
        store.accountSwitchGrace = .zero
        store.accountSwitchWindDownLimit = .zero
        let tab = store.newSession(in: project, agent: agent)
        store.apply(.activity(.idle), to: tab.id)
        return Rig(store: store, preferences: preferences, ledger: ledger, resolver: resolver, first: first,
                   second: second, third: third, solo: solo, daemons: daemons, notices: notices,
                   provider: provider, tab: tab, project: project, loose: dir("loose"))
    }

    private func reading(_ account: AgentAccount, _ utilization: Double) -> UsageReading {
        UsageReading(account: CapacityPreferences.accountRef(account),
                     windows: [UsageWindow(name: "5h", utilization: utilization, resetsAt: nil)],
                     readAt: Date(), source: "test", hardRejection: false)
    }

    /// Decided from `rig.loose` unless `pooled`: naming is tested apart from the pool restriction.
    private func decide(_ rig: Rig, _ target: String, current: AgentAccount? = nil, pooled: Bool = false) -> AccountSwitchDecision {
        rig.resolver.switchDecision(agent: .claude, project: (pooled ? rig.project : rig.loose).path,
                                    current: current ?? rig.first, target: target)
    }

    private func settle(_ rig: Rig) async {
        for _ in 0..<2000 where rig.store.rollingOver.contains(rig.tab.id) { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertFalse(rig.store.rollingOver.contains(rig.tab.id), "the move finished")
    }

    private func session(_ rig: Rig) -> Session? {
        rig.store.repos.flatMap(\.sessions).first { $0.id == rig.tab.id }
    }

    // MARK: Target resolution

    func testATargetMatchesAnEmailCaseInsensitively() {
        let rig = rig()
        XCTAssertEqual(decide(rig, "SECOND@example.COM"), .move(to: rig.second, note: nil))
    }

    func testATargetMatchesADisplayNameCaseInsensitively() {
        let rig = rig()
        XCTAssertEqual(decide(rig, "  solo "), .move(to: rig.solo, note: nil))
    }

    func testATargetMatchesAnAccountId() {
        let rig = rig()
        XCTAssertEqual(decide(rig, rig.third.id.uuidString.lowercased()), .move(to: rig.third, note: nil))
    }

    func testATargetMatchesAPoolByLabelAndById() {
        let rig = rig()
        XCTAssertEqual(decide(rig, "team"), .move(to: rig.second, note: nil))
        XCTAssertEqual(decide(rig, "TEAM"), .move(to: rig.second, note: nil))
    }

    func testTheCurrentAccountIsANoOpNotAMove() {
        let rig = rig()
        XCTAssertEqual(decide(rig, "first"), .stay(rig.first))
        XCTAssertEqual(decide(rig, "first@example.com"), .stay(rig.first))
    }

    func testAnAmbiguousTargetListsItsCandidates() {
        let rig = rig()
        let twin = AgentAccount(agent: .claude, displayName: "second", home: dir("twin"))
        rig.preferences.preferences.accountList.entries.append(.account(twin))
        guard case .refuse(let message) = decide(rig, "Second") else { return XCTFail("expected a refusal") }
        XCTAssertTrue(message.contains("more than one"), message)
        XCTAssertTrue(message.contains("Second@Example.com"), "names a candidate by email: \(message)")
        XCTAssertTrue(message.contains("“second”"), message)
    }

    func testAPoolAndAnAccountSharingANameAreAmbiguous() {
        let rig = rig()
        let namesake = AgentAccount(agent: .claude, displayName: "Team", home: dir("namesake"))
        rig.preferences.preferences.accountList.entries.append(.account(namesake))
        guard case .refuse(let message) = decide(rig, "team") else { return XCTFail("expected a refusal") }
        XCTAssertTrue(message.contains("pool “Team”") && message.contains("“Team”"), message)
    }

    func testAnUnknownTargetListsTheValidChoices() {
        let rig = rig()
        guard case .refuse(let message) = decide(rig, "nobody") else { return XCTFail("expected a refusal") }
        XCTAssertTrue(message.contains("“nobody”"), message)
        for choice in ["pool “Team”", "“First” (first@example.com)", "“Solo”"] {
            XCTAssertTrue(message.contains(choice), "\(choice) in: \(message)")
        }
    }

    func testARemovedAccountIsNeitherMatchedNorOffered() {
        let rig = rig()
        guard case .refuse(let message) = decide(rig, "gone@example.com") else { return XCTFail("expected a refusal") }
        XCTAssertFalse(message.contains("Gone"), message)
        guard case .refuse = decide(rig, "Gone") else { return XCTFail("a removed account is not a target") }
    }

    func testAnotherAgentsAccountsAreNeverTargets() {
        let rig = rig()
        guard case .refuse(let message) = decide(rig, "codex@example.com") else { return XCTFail("expected a refusal") }
        XCTAssertFalse(message.contains("Codexy"), "never offered: \(message)")
        guard case .refuse = decide(rig, "Codexy") else { return XCTFail("another agent's account is not a target") }
    }

    func testAnEmptyTargetListsTheChoices() {
        let rig = rig()
        guard case .refuse(let message) = decide(rig, "  ") else { return XCTFail("expected a refusal") }
        XCTAssertTrue(message.contains("Choices:"), message)
    }

    // MARK: A pooled project

    func testAPooledProjectRefusesAnAccountOutsideItsPoolAndSaysWhy() {
        let rig = rig()
        guard case .refuse(let message) = decide(rig, "solo@example.com", pooled: true) else {
            return XCTFail("an account outside the project's pool is not a target")
        }
        XCTAssertTrue(message.contains("pool “Team”"), message)
        XCTAssertFalse(message.contains("Solo"), "never offered: \(message)")
    }

    func testAPooledProjectMovesToItsOwnMembersAndPoolByAnyName() {
        let rig = rig()
        XCTAssertEqual(decide(rig, rig.third.id.uuidString, pooled: true), .move(to: rig.third, note: nil))
        XCTAssertEqual(decide(rig, "second@example.com", pooled: true), .move(to: rig.second, note: nil))
        XCTAssertEqual(decide(rig, "team", pooled: true), .move(to: rig.second, note: nil))
    }

    func testAPooledProjectIgnoresANamesakeOutsideItsPool() {
        let rig = rig()
        let twin = AgentAccount(agent: .claude, displayName: "second", home: dir("twin"))
        rig.preferences.preferences.accountList.entries.append(.account(twin))
        XCTAssertEqual(decide(rig, "Second", pooled: true), .move(to: rig.second, note: nil))
    }

    func testAPoolDefaultCountsAsTheProjectsPool() {
        let rig = rig()
        rig.preferences.setAccountDefault(.pool("team"), for: .claude)
        guard case .refuse = decide(rig, "Solo") else { return XCTFail("the agent's pool default restricts too") }
    }

    func testAPooledProjectsChoicesAreItsPoolAloneWithUsageAndTheCurrentAccount() {
        let rig = rig()
        let resets = Date(timeIntervalSince1970: 1_800_000_000)
        rig.ledger.ingest(UsageReading(account: CapacityPreferences.accountRef(rig.second),
                                       windows: [UsageWindow(name: "five_hour", utilization: 0.4, resetsAt: resets)],
                                       readAt: Date(), source: "test", hardRejection: false))
        let choices = rig.resolver.choices(agent: .claude, project: rig.project.path, current: rig.solo)
        XCTAssertEqual(choices.pools.map(\.id), ["team"])
        XCTAssertEqual(choices.accounts, [], "no account outside the pool")
        XCTAssertEqual(choices.pools[0].members[1].windows, [WireUsageWindow(name: "five_hour", utilization: 0.4, resetsAt: resets)])
        XCTAssertNil(choices.pools[0].members[2].windows, "never read")
        XCTAssertEqual(choices.currentAccount?.displayName, "Solo", "named even outside the pool")
    }

    func testTheStoreAddsTheTabsContextToItsChoices() {
        let rig = rig()
        let context = WireContextUsage(usedPercent: 37, windowSize: 200_000, readAt: Date())
        rig.store.contextUsage = { $0 == rig.tab.id ? context : nil }
        XCTAssertEqual(rig.store.accountChoices(for: rig.tab.id)?.context, context)
    }

    // MARK: Pool pick

    func testAPoolPicksTheFirstMemberBelowItsLimitSkippingTheCurrentOne() {
        let rig = rig()
        rig.ledger.ingest(reading(rig.first, 0.10))    // the current account: under soft, but skipped
        rig.ledger.ingest(reading(rig.second, 0.85))   // over soft: not below its limit
        rig.ledger.ingest(reading(rig.third, 0.10))
        XCTAssertEqual(decide(rig, "Team"), .move(to: rig.third, note: nil))
    }

    func testAMemberWithNoReadingCountsAsBelowItsLimit() {
        let rig = rig()
        rig.ledger.ingest(reading(rig.third, 0.10))
        XCTAssertEqual(decide(rig, "Team"), .move(to: rig.second, note: nil), "pool order, an idle account is usable")
    }

    func testAPoolWithNoMemberBelowItsLimitRefusesNamingThePool() {
        let rig = rig()
        rig.ledger.ingest(reading(rig.second, 0.85))
        rig.ledger.ingest(reading(rig.third, 0.99))
        guard case .refuse(let message) = decide(rig, "Team") else { return XCTFail("expected a refusal") }
        XCTAssertTrue(message.contains("pool “Team”"), message)
    }

    func testAnExplicitAccountOverItsHardLimitMovesAnywayAndSaysSo() {
        let rig = rig()
        rig.ledger.ingest(reading(rig.second, 0.99))
        guard case .move(let account, let note) = decide(rig, "Second") else { return XCTFail("expected a move") }
        XCTAssertEqual(account, rig.second)
        XCTAssertTrue(note?.contains("over its hard limit") ?? false, "\(note ?? "nil")")
    }

    // MARK: The picker's list

    func testChoicesListPoolsWithMembersThenUnpooledAccountsAndMarkTheCurrentOne() {
        let rig = rig()
        rig.ledger.ingest(reading(rig.second, 0.85))
        rig.ledger.ingest(reading(rig.third, 0.99))
        let choices = rig.resolver.choices(agent: .claude, project: rig.loose.path, current: rig.first)
        XCTAssertEqual(choices.current, rig.first.id.uuidString)
        XCTAssertNil(choices.assignedPool)
        XCTAssertEqual(choices.pools.map(\.id), ["team"])
        XCTAssertEqual(choices.pools[0].isAssigned, false)
        XCTAssertEqual(choices.pools[0].members.map(\.displayName), ["First", "Second", "Third"])
        XCTAssertEqual(choices.pools[0].members.map(\.isCurrent), [true, false, false])
        XCTAssertEqual(choices.pools[0].members.map(\.state), ["unknown", "overSoft", "overHard"])
        XCTAssertEqual(choices.pools[0].members[1].email, "Second@Example.com")
        XCTAssertNil(choices.pools[0].members[2].email)
        XCTAssertEqual(choices.accounts.map(\.displayName), ["Solo"], "no removed account, no other agent's")
    }

    // MARK: Refusals

    func testAnUnknownTabIsRefused() {
        let rig = rig()
        let result = rig.store.requestAccountSwitch(UUID(), target: "Second")
        XCTAssertEqual(result.ok, false)
        XCTAssertTrue(result.message.contains("No such tab"))
        XCTAssertNil(rig.store.accountChoices(for: UUID()))
    }

    func testAnAgentThatCannotTransferAConversationIsRefused() {
        let rig = rig(agent: .gemini)
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.message.contains("cannot carry a conversation"), result.message)
        XCTAssertTrue(rig.store.rollingOver.isEmpty)
    }

    /// The 2026-10-15 report: `/switch-account me@…` was refused as "mid-turn" because the
    /// request arrives while the slash command's own run has the agent busy. Accepted now, and
    /// the run ending on its own within the grace costs no Escape and queues no continuation.
    func testATypedSwitchWaitsOutItsOwnCommandsTurnAndInterruptsNothing() async {
        let rig = rig()
        let composer = Composer("❯")
        rig.store.injectorOverride = composer
        rig.store.accountSwitchGrace = .seconds(5)
        rig.store.apply(.activity(.busy), to: rig.tab.id)
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertTrue(result.ok, result.message)
        rig.store.apply(.activity(.idle), to: rig.tab.id)   // the command returned
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertEqual(composer.escapes, 0, "nothing was running but the command itself")
        XCTAssertNil(rig.store.pendingPrompts[rig.tab.id], "nothing to continue")
    }

    /// A paired phone is told the tab is moving for as long as it moves, and told when it is
    /// done: `session.moving` goes out as the move is scheduled and clears when it ends. The
    /// attached replicator fails the test if the snapshot and the events ever disagree.
    func testAPhoneIsToldWhileTheTabMovesToAnotherAccount() async {
        let rig = rig()
        let replicator = attachedReplicator(to: rig.store)
        rig.store.injectorOverride = Composer("❯")
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        XCTAssertEqual(FleetProjection.snapshot(of: rig.store).projects.flatMap(\.sessions)
            .first { $0.id == rig.tab.id }?.moving, WireSessionMove.account)
        await settle(rig)
        let moves = replicator.recorded.compactMap { event -> String?? in
            if case .sessionMovingChanged(let id, let moving) = event, id == rig.tab.id { return moving }
            return nil
        }
        XCTAssertEqual(moves, [WireSessionMove.account, nil])
        XCTAssertNil(FleetProjection.snapshot(of: rig.store).projects.flatMap(\.sessions)
            .first { $0.id == rig.tab.id }?.moving)
    }

    func testALaneTabStaysInItsLaneOnAnotherAccount() async throws {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        let lane = LaneRef(branch: "fc/a-1a2b3c4d", worktree: dir("project.fc/a-1a2b3c4d").path, index: 1)
        let id = try await rig.store.createSession(agent: .claude, in: rig.project.path, account: rig.first.id, lane: lane).get()
        // Its agent went to main, so the tab followed it there.
        rig.store.applyRegistry([99_999_999: .init(pid: 99_999_999, sessionID: id, activity: .idle, waitingFor: nil, startedAt: 1,
                                                   cwd: rig.project.path, procStart: "now")])
        XCTAssertEqual(rig.store.session(for: id)?.transcriptDirectory, rig.project.path, "precondition")
        func transcript(_ account: AgentAccount, _ folder: String) -> URL {
            ClaudeSession.transcriptURL(sessionID: id, workingDirectory: folder, projectsRoot: account.home.appendingPathComponent("projects"))
        }
        let old = transcript(rig.first, rig.project.path)
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "history".write(to: old, atomically: true, encoding: .utf8)
        XCTAssertTrue(rig.store.requestAccountSwitch(id, target: "Second").ok)
        for _ in 0..<2000 where rig.store.rollingOver.contains(id) { try? await Task.sleep(nanoseconds: 1_000_000) }
        let moved = try XCTUnwrap(rig.store.session(for: id))
        XCTAssertEqual(moved.accountID, rig.second.id)
        XCTAssertEqual(moved.lane, lane)
        XCTAssertEqual(moved.transcriptDirectory, lane.worktree)
        XCTAssertEqual(rig.provider.configs.last?.workingDirectory, lane.worktree)
        XCTAssertEqual(try String(contentsOf: transcript(rig.second, lane.worktree), encoding: .utf8), "history")
        XCTAssertFalse(FileManager.default.fileExists(atPath: transcript(rig.second, rig.project.path).path), "one copy")
    }

    /// The picker's false positive: a background subagent lifts `activity` to busy over an
    /// idle composer. The agent is not interrupted, but the subagent dies with the process the
    /// move retires, so the resumed agent is told to carry on.
    func testABackgroundSubagentIsNotInterruptedButTheResumedAgentContinues() async {
        let rig = rig()
        let composer = Composer("❯")
        rig.store.injectorOverride = composer
        rig.store.applySubagentCount(rig.tab.id, 1)
        XCTAssertEqual(rig.store.statuses[rig.tab.id]?.activity, .busy, "precondition: lifted to busy")
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertEqual(composer.escapes, 0, "an idle composer never takes an Escape")
        XCTAssertEqual(rig.store.pendingPrompts[rig.tab.id]?.text, SessionStore.accountSwitchContinuePrompt)
    }

    /// A real turn is interrupted, the conversation moved, and the resumed agent told to carry
    /// on. Past the wind-down limit the move goes ahead even if the turn never ended.
    func testAMidTurnTabIsInterruptedMovedAndContinued() async {
        let rig = rig()
        let composer = Composer("❯\u{a0}typed mid-turn")
        rig.store.injectorOverride = composer
        rig.store.accountSwitchWindDownLimit = .milliseconds(50)
        rig.store.apply(.activity(.busy), to: rig.tab.id)
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertTrue(result.ok, result.message)
        XCTAssertTrue(rig.daemons.terminated.isEmpty, "answered before anything is stopped")
        await settle(rig)
        XCTAssertEqual(composer.escapes, 1, "interrupted with the agent's stop key")
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertEqual(rig.daemons.terminated, [rig.tab.id])
        XCTAssertEqual(rig.store.pendingPrompts[rig.tab.id]?.text, SessionStore.accountSwitchContinuePrompt)
        XCTAssertEqual(rig.store.pendingDrafts[rig.tab.id]?.text, "typed mid-turn", "the draft still comes along")
    }

    /// Reported 2026-12-21: a turn died on the account ("can't use your Claude subscription"),
    /// which left the tab idle, so the move found nothing running and the resumed agent sat at
    /// an empty composer until the user typed "Keep going". A dead account is the usual reason
    /// to switch at all.
    func testATabWhoseLastTurnFailedContinuesOnTheNewAccount() async {
        let rig = rig()
        let composer = Composer("❯\u{a0}half a thought")
        rig.store.injectorOverride = composer
        rig.store.apply(.apiError(SessionAPIError(status: 403, kind: "oauth_org_not_allowed")), to: rig.tab.id)
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertEqual(composer.escapes, 0, "nothing was running to interrupt")
        XCTAssertEqual(rig.store.pendingPrompts[rig.tab.id]?.text, SessionStore.accountSwitchRetryPrompt)
        XCTAssertEqual(rig.store.pendingDrafts[rig.tab.id]?.text, "half a thought", "the draft still comes along")
    }

    /// The command that asks for the move can itself read as progress and clear the failure
    /// before the move starts (an agent whose hook or command writes a user record).
    func testAFailureClearedByTheSwitchCommandItselfStillContinues() async {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        rig.store.apply(.apiError(SessionAPIError(status: 429, kind: "rate_limit")), to: rig.tab.id)
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        rig.store.apply(.apiError(nil), to: rig.tab.id)
        await settle(rig)
        XCTAssertEqual(rig.store.pendingPrompts[rig.tab.id]?.text, SessionStore.accountSwitchRetryPrompt)
    }

    /// A finished turn is not restarted: there is nothing to carry on with.
    func testATabWhoseLastTurnFinishedIsNotTypedInto() async {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        rig.store.apply(.apiError(SessionAPIError(status: 529, kind: "overloaded")), to: rig.tab.id)
        rig.store.apply(.apiError(nil), to: rig.tab.id)
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertNil(rig.store.pendingPrompts[rig.tab.id])
    }

    func testASwarmAgentIsRefused() {
        let rig = rig()
        let swarm = SwarmRig()
        var agent = swarm.agent("BlueLake", state: .working, task: "fx-1")
        agent.session = rig.tab.id
        swarm.store.save([swarm.record(state: .paused, agents: [agent])])
        rig.store.useSwarmService(SwarmService(store: swarm.store, backend: swarm.backend, launcher: swarm.launcher,
                                               spawner: nil, host: swarm.host, registry: RoutingCapabilityRegistry([]),
                                               clock: nil))
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.message.contains("swarm agent"), result.message)
    }

    func testASleepingTabIsRefused() {
        let rig = rig()
        rig.preferences.sleepIdleThresholdSeconds = 0
        let other = rig.store.newSession(in: rig.project, agent: .claude)
        rig.store.selectedSessionID = other.id
        rig.store.sleepController.tick()
        XCTAssertTrue(rig.store.sleepController.asleep.contains(rig.tab.id), "precondition: the tab froze")
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.message.contains("asleep"), result.message)
    }

    func testTheCurrentAccountAnswersAlreadyOnAndMovesNothing() {
        let rig = rig()
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "first@example.com")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.message, "Already on “First”.")
        XCTAssertNil(result.to)
        XCTAssertTrue(rig.store.rollingOver.isEmpty)
    }

    /// The thaw's rollover already waits for a drawable display (`wakeIfAsleep`); a requested
    /// switch did not, so one made while the display slept retired the agent and built an
    /// inert terminal. Nothing may be stopped until a terminal can be built.
    func testASwitchWithTheDisplayAsleepAndUnwakeableStopsNothing() async {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        rig.store.display = SleepingDisplay()
        rig.store.displayWaker = UnwakeableDisplay()
        let configsBefore = rig.provider.configs.count

        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)

        XCTAssertEqual(rig.daemons.terminated, [], "the agent was not stopped")
        XCTAssertEqual(rig.provider.configs.count, configsBefore, "no inert terminal was built")
        XCTAssertEqual(session(rig)?.accountID, rig.first.id, "still on first")
        XCTAssertTrue(rig.notices.posted.last?.body.contains("display is asleep") ?? false)
    }

    func testASecondRequestWhileOneIsMovingIsRefused() async {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        let again = rig.store.requestAccountSwitch(rig.tab.id, target: "Third")
        XCTAssertFalse(again.ok)
        XCTAssertTrue(again.message.contains("already moving"), again.message)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id, "only the first request moved it")
    }

    // MARK: The move

    func testALiveIdleTabMovesToAPoolMemberWithItsDraftAndLease() async throws {
        let rig = rig()
        let id = rig.tab.pinnedConversationID
        let transcript = ClaudeSession.transcriptURL(
            sessionID: id, workingDirectory: rig.tab.transcriptDirectory,
            projectsRoot: rig.first.home.appendingPathComponent("projects"))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{\"turn\":1}\n".write(to: transcript, atomically: true, encoding: .utf8)
        rig.store.injectorOverride = Composer("❯\u{a0}half a thought")
        rig.ledger.ingest(reading(rig.second, 0.90))   // over soft: the pool skips it
        let configsBefore = rig.provider.configs.count

        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Team")

        // Answered first: nothing has been killed or moved when the reply is in hand.
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.to, "Third")
        XCTAssertTrue(rig.daemons.terminated.isEmpty, "the asking process is still alive to read its answer")
        XCTAssertTrue(rig.store.rollingOver.contains(rig.tab.id))
        XCTAssertEqual(session(rig)?.accountID, rig.first.id)

        await settle(rig)

        XCTAssertEqual(session(rig)?.accountID, rig.third.id, "same tab, now on third")
        XCTAssertEqual(session(rig)?.pinnedConversationID, id, "same conversation")
        let moved = ClaudeSession.transcriptURL(
            sessionID: id, workingDirectory: rig.tab.transcriptDirectory,
            projectsRoot: rig.third.home.appendingPathComponent("projects"))
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "{\"turn\":1}\n")
        XCTAssertEqual(rig.daemons.terminated, [rig.tab.id], "the live agent on first is retired")
        let relaunch = try XCTUnwrap(rig.provider.configs.dropFirst(configsBefore).last)
        XCTAssertTrue(relaunch.initialInput?.contains("claude --resume \(id.uuidString.lowercased())") ?? false,
                      "resumed, not launched fresh: \(relaunch.initialInput ?? "nil")")
        XCTAssertEqual(relaunch.environmentVariables["CLAUDE_CONFIG_DIR"], rig.third.home.path)
        XCTAssertEqual(rig.store.accountResolver?.leases(heldBy: rig.tab.id).map(\.account.id), [rig.third.id],
                       "the old lease is released and the pool member's taken")
        XCTAssertEqual(rig.ledger.activeLeases(pool: "team").map(\.account.id), [rig.third.id])
        XCTAssertEqual(rig.store.pendingDrafts[rig.tab.id]?.text, "half a thought")
        let notice = try XCTUnwrap(rig.notices.posted.last)
        XCTAssertTrue(notice.title.contains("Moved to “Third”"), notice.title)
        XCTAssertTrue(notice.body.contains("You asked"), "says the user asked, not that a limit was hit: \(notice.body)")
        XCTAssertFalse(notice.title.contains("over its limit"))
    }

    // MARK: - Claude's "This session belongs to another account" dialog

    private static let accountDialogSwitch = "CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"

    /// Signs `account`'s home in, as claude records it.
    private func signIn(_ account: AgentAccount, as login: String, organization: String) throws {
        try #"{"oauthAccount":{"accountUuid":"\#(login)","organizationUuid":"\#(organization)"}}"#
            .write(to: account.home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
    }

    /// A transcript started by `login`, and `padding` bytes of conversation after that record.
    @discardableResult
    private func writeTranscript(_ id: UUID, of tab: Session, in account: AgentAccount, startedBy login: String,
                                 organization: String, padding: Int = 0) throws -> URL {
        let url = ClaudeSession.transcriptURL(sessionID: id, workingDirectory: tab.transcriptDirectory,
                                              projectsRoot: account.home.appendingPathComponent("projects"))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let owner = #"{"type":"session-owner","accountUuid":"\#(login)","organizationUuid":"\#(organization)","via":"login"}"#
        try (owner + "\n" + #"{"type":"user","pad":""# + String(repeating: "x", count: padding) + "\"}\n")
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Claude 2.1.339 stops a resume under another login on a dialog whose only way on is a copy:
    /// a new conversation id, renamed "<name> (Branch)". Reported 2026-12-16.
    func testAMovedConversationResumesWithClaudesAccountDialogOff() async throws {
        let rig = rig()
        try signIn(rig.first, as: "login-1", organization: "org-1")
        try signIn(rig.second, as: "login-2", organization: "org-2")
        // Longer than the tail that is read, so the owner is only in the head.
        try writeTranscript(rig.tab.pinnedConversationID, of: rig.tab, in: rig.first, startedBy: "login-1",
                            organization: "org-1", padding: 400_000)
        XCTAssertNil(rig.provider.configs.last?.environmentVariables[Self.accountDialogSwitch],
                     "a tab on its own login keeps claude's check")

        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)

        XCTAssertEqual(rig.provider.configs.last?.environmentVariables[Self.accountDialogSwitch], "1")
        // Claude never rewrites the owner, so every later resume needs it as well as the first.
        let moved = try XCTUnwrap(session(rig))
        let adapter = rig.store.adapter(for: AgentInstance(agent: .claude, account: rig.second.id))
        XCTAssertEqual(rig.store.launchEnvironment(for: moved, adapter: adapter, orphaned: false)[Self.accountDialogSwitch], "1")
    }

    /// Two organizations under one login are two owners to claude.
    func testAnotherOrganizationOfTheSameLoginCountsAsMoved() throws {
        let rig = rig()
        try signIn(rig.first, as: "login-1", organization: "org-1")
        try signIn(rig.second, as: "login-1", organization: "org-2")
        try writeTranscript(rig.tab.pinnedConversationID, of: rig.tab, in: rig.first, startedBy: "login-1", organization: "org-2")
        let adapter = rig.store.adapter(for: AgentInstance(agent: .claude, account: rig.first.id))
        XCTAssertEqual(rig.store.launchEnvironment(for: rig.tab, adapter: adapter, orphaned: false)[Self.accountDialogSwitch], "1")
    }

    /// The dialog guards a conversation that is not the user's. Only their own logins turn it off.
    func testAStrangersConversationStillGetsClaudesDialog() throws {
        let rig = rig()
        try signIn(rig.first, as: "login-1", organization: "org-1")
        try signIn(rig.second, as: "login-2", organization: "org-2")
        try writeTranscript(rig.tab.pinnedConversationID, of: rig.tab, in: rig.first, startedBy: "stranger", organization: "org-9")
        let adapter = rig.store.adapter(for: AgentInstance(agent: .claude, account: rig.first.id))
        XCTAssertNil(rig.store.launchEnvironment(for: rig.tab, adapter: adapter, orphaned: false)[Self.accountDialogSwitch])
    }

    private func repinTitle(copyStartedBy login: String, named title: String = "Concept Codes (Branch)") throws -> (title: String?, pending: String?) {
        let rig = rig()
        let copy = UUID()
        try writeTranscript(rig.tab.pinnedConversationID, of: rig.tab, in: rig.first, startedBy: "login-2", organization: "org")
        try writeTranscript(copy, of: rig.tab, in: rig.first, startedBy: login, organization: "org")
        func row(_ id: UUID) -> [pid_t: ClaudeStatusFile.Entry] {
            [4242: ClaudeStatusFile.Entry(pid: 4242, sessionID: id, activity: .idle, waitingFor: nil, startedAt: 1, procStart: "p")]
        }
        rig.store.applyExternalTitle(rig.tab.id, "Concept Codes")   // not `rename`, which queues one itself
        rig.store.titleResolver = { _, _, done in done(title) }
        rig.store.applyRegistry(row(rig.tab.pinnedConversationID))
        rig.store.applyRegistry(row(copy))
        XCTAssertEqual(session(rig)?.pinnedConversationID, copy, "the tab follows the copy")
        return (session(rig)?.title, rig.store.pendingRenamesForTesting[rig.tab.id])
    }

    /// "Copy to … and continue" in that dialog, answered by hand.
    func testATabKeepsItsNameWhenClaudeCopiesItToAnotherAccount() throws {
        let result = try repinTitle(copyStartedBy: "login-1")
        XCTAssertEqual(result.title, "Concept Codes")
        XCTAssertEqual(result.pending, "Concept Codes", "claude is told the name too, or its next record brings (Branch) back")
    }

    func testATabKeepsItsNameWhenClaudeShortenedItInTheCopy() throws {
        XCTAssertEqual(try repinTitle(copyStartedBy: "login-1", named: "Concept Co (Branch)").title, "Concept Codes")
    }

    /// An in-session `/resume` of a conversation another login started is not a copy.
    func testResumingAnotherAccountsConversationTakesItsName() throws {
        XCTAssertEqual(try repinTitle(copyStartedBy: "login-1", named: "Other Work").title, "Other Work")
    }

    func testABranchOnTheSameAccountStillTakesItsNewName() throws {
        XCTAssertEqual(try repinTitle(copyStartedBy: "login-2").title, "Concept Codes (Branch)")
    }

    /// The "Concept Codes" report (2026-10-13): the old agent outlived the move — its daemon had
    /// no pidfile — and its registry row kept the tab anchored to it. The resumed agent's
    /// question read as the old one's idle `shell`, and no phone was ever offered it.
    func testAMovedTabFollowsTheResumedAgentEvenWhileTheOldOneLingers() async {
        let rig = rig()
        let id = rig.tab.pinnedConversationID
        let old = ClaudeStatusFile.Entry(pid: 34307, sessionID: id, activity: .idle, waitingFor: nil,
                                         startedAt: 1, procStart: "old")
        rig.store.applyRegistry([old.pid: old])
        rig.store.injectorOverride = Composer("❯")
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)

        let lingering = ClaudeStatusFile.Entry(pid: 34307, sessionID: id, activity: .idle, waitingFor: nil,
                                               startedAt: 1, procStart: "old", reportsBackgroundWork: true)
        let resumed = ClaudeStatusFile.Entry(pid: 17193, sessionID: id, activity: .waiting,
                                             waitingFor: "input needed", startedAt: 2, procStart: "new")
        rig.store.applyRegistry([lingering.pid: lingering, resumed.pid: resumed])
        XCTAssertEqual(rig.store.statuses[rig.tab.id]?.activity, .waiting,
                       "the tab reads the resumed agent, not the one the move retired")
    }

    func testAMoveOutOfTheAssignedPoolIsRefusedAndMovesNothing() {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Solo")
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.message.contains("pool “Team”"), result.message)
        XCTAssertTrue(rig.store.rollingOver.isEmpty)
        XCTAssertEqual(session(rig)?.accountID, rig.first.id)
    }

    func testAnExplicitOverHardAccountIsMovedToAndTheResultSaysSo() async {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        rig.ledger.ingest(reading(rig.second, 0.99))
        let result = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertTrue(result.ok)
        XCTAssertTrue(result.message.contains("over its hard limit"), result.message)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
    }

    func testATurnStartedAfterTheAnswerIsWoundDownAndTheMoveStillHappens() async {
        let rig = rig()
        let composer = Composer("❯")
        rig.store.injectorOverride = composer
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        rig.store.apply(.activity(.busy), to: rig.tab.id)   // before the scheduled move looks again
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertGreaterThanOrEqual(composer.escapes, 1)
        XCTAssertEqual(rig.store.pendingPrompts[rig.tab.id]?.text, SessionStore.accountSwitchContinuePrompt)
    }

    func testAnUnreadableComposerStillMovesAndSaysTheDraftStayedBehind() async {
        let rig = rig()   // no injector, no surface: the composer cannot be read
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
        XCTAssertTrue(rig.notices.posted.contains { $0.title.contains("Unsent text not carried") })
        XCTAssertNil(rig.store.pendingDrafts[rig.tab.id])
    }

    func testAFailedCopyLeavesTheLiveAgentWhereItIs() async throws {
        let rig = rig()
        let id = rig.tab.pinnedConversationID
        let transcript = ClaudeSession.transcriptURL(
            sessionID: id, workingDirectory: rig.tab.transcriptDirectory,
            projectsRoot: rig.first.home.appendingPathComponent("projects"))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{\"turn\":1}\n".write(to: transcript, atomically: true, encoding: .utf8)
        // A FILE where the destination's projects directory belongs: the copy cannot be made.
        try "x".write(to: rig.second.home.appendingPathComponent("projects"), atomically: true, encoding: .utf8)
        rig.store.injectorOverride = Composer("❯")
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok)
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.first.id)
        XCTAssertTrue(rig.daemons.terminated.isEmpty, "nothing is killed when the conversation could not be carried")
        XCTAssertTrue(rig.notices.posted.last?.title.contains("Could not move") ?? false)
    }

    // MARK: account.pick

    func testAPickSelectsTheTabAndPresentsThePicker() {
        let rig = rig()
        let result = rig.store.requestAccountPick(rig.tab.id)
        XCTAssertTrue(result.ok, result.message)
        XCTAssertNil(result.to, "nothing moves until the user chooses")
        XCTAssertEqual(rig.store.accountPickRequest?.session, rig.tab.id)
        XCTAssertEqual(rig.store.selectedSessionID, rig.tab.id)
        XCTAssertTrue(rig.store.rollingOver.isEmpty)
    }

    func testAPickOfATabThatCannotMoveIsRefusedAndOpensNothing() {
        let rig = rig()
        XCTAssertFalse(rig.store.requestAccountPick(UUID()).ok)
        XCTAssertNil(rig.store.accountPickRequest)

        rig.store.injectorOverride = Composer("❯")
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "Second").ok, "a move is under way")
        let busy = rig.store.requestAccountPick(rig.tab.id)
        XCTAssertFalse(busy.ok)
        XCTAssertTrue(busy.message.contains("already moving"), busy.message)
        XCTAssertNil(rig.store.accountPickRequest)

        let gemini = self.rig(agent: .gemini)
        let refused = gemini.store.requestAccountPick(gemini.tab.id)
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.message.contains("cannot carry a conversation"), refused.message)
        XCTAssertNil(gemini.store.accountPickRequest)
    }

    /// The picker's own row calls the same `requestAccountSwitch` the CLI does.
    func testChoosingInThePickerMovesTheTab() async {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        XCTAssertTrue(rig.store.requestAccountPick(rig.tab.id).ok)
        let answer = rig.store.requestAccountSwitch(rig.tab.id, target: "Second")
        XCTAssertEqual(answer.to, "Second")
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(condition(), what)
    }

    func testAGrokBlockedPromptCardIsDiscardedWithItsKeyThenReturn() async {
        let rig = rig(agent: .grok)
        rig.store.grokBlockedCardPoll = .milliseconds(1)
        let screen = GrokBlockedCard(showsCard: true)
        rig.store.injectorOverride = screen
        XCTAssertTrue(rig.store.requestAccountPick(rig.tab.id).ok)
        await waitFor("the card was discarded") { screen.returns == 1 }
        XCTAssertEqual(screen.keys, ["3"])
        XCTAssertFalse(screen.showsCard)
    }

    /// A digit that already discarded the card must not be followed by a Return: it would go to the
    /// composer, and submit whatever draft the user had there.
    func testNoReturnFollowsADigitThatAlreadyDiscardedTheCard() async {
        let rig = rig(agent: .grok)
        rig.store.grokBlockedCardPoll = .milliseconds(1)
        let screen = GrokBlockedCard(showsCard: true, digitDiscards: true)
        rig.store.injectorOverride = screen
        XCTAssertTrue(rig.store.requestAccountPick(rig.tab.id).ok)
        await waitFor("the digit was sent") { !screen.keys.isEmpty }
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(screen.keys, ["3"])
        XCTAssertEqual(screen.returns, 0)
    }

    func testNothingIsTypedWhenNoBlockedPromptCardAppears() async {
        let rig = rig(agent: .grok)
        rig.store.grokBlockedCardPoll = .milliseconds(1)
        let screen = GrokBlockedCard(showsCard: false)
        rig.store.injectorOverride = screen
        XCTAssertTrue(rig.store.requestAccountSwitch(rig.tab.id, target: "no such account").ok == false)
        await waitFor("the screen was watched") { screen.reads >= SessionStore.grokBlockedCardAttempts }
        XCTAssertTrue(screen.keys.isEmpty)
        XCTAssertEqual(screen.returns, 0)
    }

    func testOtherAgentsNeverLookForTheCard() async {
        let rig = rig()
        rig.store.grokBlockedCardPoll = .milliseconds(1)
        let screen = GrokBlockedCard(showsCard: true)
        rig.store.injectorOverride = screen
        XCTAssertTrue(rig.store.requestAccountPick(rig.tab.id).ok)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(screen.reads, 0)
        XCTAssertTrue(screen.keys.isEmpty)
    }

    // MARK: Control scope

    func testControlScopeAllowsOnlyOwnTabSwitchesUnderOwnSession() {
        let me = UUID(), other = UUID()
        let mine = FleetRequest.accountSwitch(session: me, target: "x")
        let theirs = FleetRequest.accountSwitch(session: other, target: "x")
        for level in [ControlScopeLevel.full] {
            XCTAssertTrue(ControlScope.permits(theirs, level: level, caller: .session(me)))
        }
        XCTAssertTrue(ControlScope.permits(mine, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(theirs, level: .ownSession, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(theirs, level: .ownSession, caller: .human), "a human shell is never scoped")
        XCTAssertFalse(ControlScope.permits(mine, level: .readOnly, caller: .session(me)), "a switch is a write")
        XCTAssertFalse(ControlScope.permits(mine, level: .ownSession, caller: .invalid))
        XCTAssertTrue(ControlScope.permits(.accountList(session: other), level: .readOnly, caller: .session(me)),
                      "listing reads only")
    }

    /// A pick puts a window in front of the user and leads to a move, so it is scoped like a switch.
    func testControlScopeTreatsAPickLikeASwitch() {
        let me = UUID(), other = UUID()
        XCTAssertTrue(ControlScope.permits(.accountPick(session: me), level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(.accountPick(session: other), level: .ownSession, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(.accountPick(session: other), level: .full, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(.accountPick(session: other), level: .ownSession, caller: .human))
        XCTAssertFalse(ControlScope.permits(.accountPick(session: me), level: .readOnly, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(.accountPick(session: me), level: .ownSession, caller: .invalid))
        XCTAssertFalse(ControlScope.permits(.accountPick(session: me), level: .full, caller: .intakeRunner(UUID())))
    }

    // MARK: Wire

    func testTheAccountRequestsAndRepliesRoundTripTheWire() throws {
        let id = UUID()
        for request in [FleetRequest.accountList(session: id), .accountSwitch(session: id, target: "a b@c.d"), .accountPick(session: id)] {
            let data = try JSONEncoder().encode(request)
            XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: data), request)
        }
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(FleetRequest.accountSwitch(session: id, target: "t")), encoding: .utf8))
        XCTAssertTrue(json.contains("\"op\":\"account.switch\""), json)
        let pick = try XCTUnwrap(String(data: JSONEncoder().encode(FleetRequest.accountPick(session: id)), encoding: .utf8))
        XCTAssertTrue(pick.contains("\"op\":\"account.pick\""), pick)
        XCTAssertTrue(pick.contains(id.uuidString), pick)
        let choices = WireAccountChoices(agent: "claude", current: "a", assignedPool: nil, pools: [
            WireAccountPoolChoice(id: "p", label: "P", isAssigned: false, members: [
                WireAccountChoice(id: "a", displayName: "A", email: nil, state: "unknown", isCurrent: true),
            ]),
        ], accounts: [])
        for (frame, cid) in [(ServerFrame.accountChoices(cid: 3, choices), 3),
                             (.accountSwitched(cid: 4, WireAccountSwitchResult(ok: true, message: "m", to: "B")), 4)] {
            let data = try JSONEncoder().encode(frame)
            XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: data), frame)
            XCTAssertEqual(frame.correlationID, cid)
            XCTAssertFalse(frame.continuesStream)
        }
    }

    // MARK: Over the real local control socket

    func testListAndSwitchRoundTripOverTheLocalControlSocket() async throws {
        let rig = rig()
        rig.store.injectorOverride = Composer("❯")
        let harness = FleetTestHarness(store: rig.store)
        let path = "/tmp/fdacct-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop(); unlink(path) }

        func ask(_ request: FleetRequest, caller: String? = nil) async throws -> ServerFrame {
            let client = FleetClient(localCaller: caller)
            defer { client.disconnect() }
            var cid: Int?
            var reply: ServerFrame?
            let ready = XCTestExpectation(description: "snapshot"); ready.assertForOverFulfill = false
            let answered = XCTestExpectation(description: "reply")
            client.onFrame = { frame in
                if case .snapshot = frame { ready.fulfill() }
                if let cid, frame.correlationID == cid { reply = frame; answered.fulfill() }
            }
            client.connect(toLocal: path, lastSeq: 0)
            await XCTWaiter().fulfillment(of: [ready], timeout: 5)
            cid = client.send(request)
            await XCTWaiter().fulfillment(of: [answered], timeout: 5)
            return try XCTUnwrap(reply)
        }

        guard case .accountChoices(_, let choices) = try await ask(.accountList(session: rig.tab.id)) else {
            return XCTFail("expected the choices")
        }
        XCTAssertEqual(choices.current, rig.first.id.uuidString)
        XCTAssertEqual(choices.pools.first?.members.count, 3)

        guard case .err(_, "unknown_session", _) = try await ask(.accountList(session: UUID())) else {
            return XCTFail("an unknown tab has no choices")
        }

        // Scoped to its own tab: another tab's switch is out of scope, its own goes through.
        harness.service.scopeLevel = { .ownSession }
        let stranger = ControlEnvironment.token(for: UUID(), secret: harness.service.controlSecret)
        guard case .err(_, "out_of_scope", _) = try await ask(.accountSwitch(session: rig.tab.id, target: "Second"), caller: stranger)
        else { return XCTFail("a tab may not move another tab") }
        XCTAssertTrue(rig.store.rollingOver.isEmpty)

        let own = ControlEnvironment.token(for: rig.tab.id, secret: harness.service.controlSecret)
        guard case .accountSwitched(_, let result) = try await ask(.accountSwitch(session: rig.tab.id, target: "Second"), caller: own)
        else { return XCTFail("expected the switch result") }
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.to, "Second")
        await settle(rig)
        XCTAssertEqual(session(rig)?.accountID, rig.second.id)
    }

    /// `account.pick` over the real socket: answered with the shared result frame at once, the
    /// picker is requested in the app, and another tab's token is out of scope.
    func testPickRoundTripsOverTheLocalControlSocket() async throws {
        let rig = rig()
        let harness = FleetTestHarness(store: rig.store)
        let path = "/tmp/fdpick-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop(); unlink(path) }

        func ask(_ request: FleetRequest, caller: String? = nil) async throws -> ServerFrame {
            let client = FleetClient(localCaller: caller)
            defer { client.disconnect() }
            var cid: Int?
            var reply: ServerFrame?
            let ready = XCTestExpectation(description: "snapshot"); ready.assertForOverFulfill = false
            let answered = XCTestExpectation(description: "reply")
            client.onFrame = { frame in
                if case .snapshot = frame { ready.fulfill() }
                if let cid, frame.correlationID == cid { reply = frame; answered.fulfill() }
            }
            client.connect(toLocal: path, lastSeq: 0)
            await XCTWaiter().fulfillment(of: [ready], timeout: 5)
            cid = client.send(request)
            await XCTWaiter().fulfillment(of: [answered], timeout: 5)
            return try XCTUnwrap(reply)
        }

        harness.service.scopeLevel = { .ownSession }
        let stranger = ControlEnvironment.token(for: UUID(), secret: harness.service.controlSecret)
        guard case .err(_, "out_of_scope", _) = try await ask(.accountPick(session: rig.tab.id), caller: stranger)
        else { return XCTFail("a tab may not open another tab's picker") }
        XCTAssertNil(rig.store.accountPickRequest)

        let own = ControlEnvironment.token(for: rig.tab.id, secret: harness.service.controlSecret)
        guard case .accountSwitched(_, let result) = try await ask(.accountPick(session: rig.tab.id), caller: own)
        else { return XCTFail("expected the pick result") }
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(rig.store.accountPickRequest?.session, rig.tab.id)
        XCTAssertTrue(rig.store.rollingOver.isEmpty, "a pick moves nothing")

        guard case .accountSwitched(_, let unknown) = try await ask(.accountPick(session: UUID()), caller: nil)
        else { return XCTFail("expected a refusal") }
        XCTAssertFalse(unknown.ok)
    }
}

// MARK: - The built `flightdeck account prompt-hook`, against a real control socket

/// The hook verb as codex and grok run it: the real `flightdeck` binary from the built app, a
/// payload on stdin, and a real Flight Deck control socket (`FleetTestHarness`) behind it.
@MainActor
final class AccountPromptHookBinaryTests: XCTestCase {
    private var harness: FleetTestHarness!
    private var path = ""
    private var store: SessionStore!
    private var tab: Session!
    private var second: AgentAccount!

    private func binary() throws -> URL {
        var url = Bundle(for: type(of: self)).bundleURL
        while url.pathExtension != "app" {
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path else { throw XCTSkip("test bundle is not inside a built app") }
            url = parent
        }
        let cli = url.appendingPathComponent("Contents/MacOS/flightdeck")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: cli.path), "no flightdeck at \(cli.path)")
        return cli
    }

    /// Stubs for the daemon, the notifier and the launch-failure alert, as `AccountSwitchTests.rig`
    /// uses: without them a grok tab that cannot launch here is closed again before the test asks for it.
    private var retained: [AnyObject] = []

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hook-bin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["first", "second"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let first = AgentAccount(agent: .grok, displayName: "First", home: dir.appendingPathComponent("first"))
        second = AgentAccount(agent: .grok, displayName: "Second", home: dir.appendingPathComponent("second"),
                              cachedIdentity: AccountIdentity(email: "second@example.com"))
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.accountList = AccountList(entries: [.account(first), .account(second)])
        let provider = AccountSwitchTests.Provider()
        retained = [provider]
        store = SessionStore(provider: provider, persistence: nil, preferences: preferences,
                             daemonControl: AccountSwitchTests.Daemons())
        store.launchFailureReporter = AccountSwitchTests.Reporter()
        store.notifier = AccountSwitchTests.Notices()
        store.sleepProbeQueue = nil
        store.statusRootOverride = dir.appendingPathComponent("status")
        store.hookEventDirectoryOverride = dir.appendingPathComponent("hooks")
        let ledger = CapacityLedger(now: { Date() })
        ledger.configure(pools: preferences.effectivePools,
                         accounts: preferences.preferences.accounts.map(CapacityPreferences.accountRef))
        store.accountResolver = AccountResolver(preferences: preferences, ledger: ledger)
        store.accountSwitchDelay = .seconds(60)   // the move itself is not under test: it must not start
        store.grokBlockedCardPoll = .milliseconds(1)
        let project = dir.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        tab = store.newSession(in: project, agent: .grok)
        store.apply(.activity(.idle), to: tab.id)
        harness = FleetTestHarness(store: store)
        path = "/tmp/fdhook-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
    }

    override func tearDown() async throws {
        harness.service.stop(); unlink(path)
    }

    /// The hook as an agent runs it: no PATH to speak of, the socket by `--socket`.
    private func run(_ agent: String, prompt: String, environment: [String: String], session: String? = nil,
                     socket: String? = nil) async throws -> (status: Int32, out: String, err: String) {
        var payload: [String: Any] = ["prompt": prompt, "hook_event_name": "UserPromptSubmit"]
        if let session { payload["session_id"] = session }
        let process = Process()
        process.executableURL = try binary()
        process.arguments = ["account", "prompt-hook", "--agent", agent, "--socket", socket ?? path]
        process.environment = ["PATH": "/usr/bin:/bin"].merging(environment) { $1 }
        let stdin = Pipe(), out = Pipe(), err = Pipe()
        process.standardInput = stdin; process.standardOutput = out; process.standardError = err
        try process.run()
        stdin.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try stdin.fileHandleForWriting.close()
        return await Task.detached {
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
        }.value
    }

    private func reason(_ out: String) throws -> String {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any], out)
        XCTAssertEqual(object["decision"] as? String, "block")
        return try XCTUnwrap(object["reason"] as? String)
    }

    func testGrokBareBlocksThePromptAndOpensThePickerOnItsOwnTab() async throws {
        let result = try await run("grok", prompt: "/switch-account", environment: ["FLIGHT_DECK_SESSION_ID": tab.id.uuidString])
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertEqual(try reason(result.out), "Choose an account in Flight Deck.")
        XCTAssertEqual(store.accountPickRequest?.session, tab.id)
        XCTAssertEqual(store.selectedSessionID, tab.id)
    }

    func testGrokWithAnArgumentSwitchesAndSaysSo() async throws {
        let result = try await run("grok", prompt: "/switch-account second@example.com",
                                   environment: ["FLIGHT_DECK_SESSION_ID": tab.id.uuidString])
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(try reason(result.out).hasPrefix("Moving this conversation to “Second”."), result.out)
        XCTAssertNil(store.accountPickRequest, "an argument needs no picker")
        XCTAssertTrue(store.rollingOver.contains(tab.id), "the move is scheduled")
    }

    func testARefusalIsTheBlockReason() async throws {
        XCTAssertTrue(store.requestAccountSwitch(tab.id, target: "second@example.com").ok, "a move is under way")
        let result = try await run("grok", prompt: "/switch-account", environment: ["FLIGHT_DECK_SESSION_ID": tab.id.uuidString])
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertEqual(try reason(result.out), "This conversation is already moving to another account.")
        XCTAssertNil(store.accountPickRequest)
        let unknown = try await run("grok", prompt: "/switch-account nobody@example.com",
                                    environment: ["FLIGHT_DECK_SESSION_ID": tab.id.uuidString])
        XCTAssertTrue(try reason(unknown.out).contains("already moving"), "the tab is still moving; that refusal comes first")
    }

    /// Everything that is not an answer is silence and exit 0: the agent is also run outside
    /// Flight Deck, and a hook that prints or fails there blocks the user's own prompts.
    func testEveryPathThatIsNotAnAnswerIsSilentAndExitsZero() async throws {
        let inTab = ["FLIGHT_DECK_SESSION_ID": tab.id.uuidString]
        for (agent, prompt, environment, session, socket) in [
            ("grok", "fix the build", inTab, nil, nil),
            ("grok", "/switch-accounts", inTab, nil, nil),
            ("codex", "refactor this", [:], tab.pinnedConversationID.uuidString, nil),
            // Ours, but no tab: grok outside Flight Deck.
            ("grok", "/switch-account", [:], nil, nil),
            ("grok", "/switch-account", ["FLIGHT_DECK_SESSION_ID": "not-a-uuid"], nil, nil),
            // codex: no thread id, and a thread that is no tab's.
            ("codex", "$flightdeck-switch-account", [:], nil, nil),
            ("codex", "$flightdeck-switch-account", [:], UUID().uuidString, nil),
            // The app is not running.
            ("grok", "/switch-account", inTab, nil, "/tmp/fdhook-nobody-home.sock"),
            ("codex", "$flightdeck-switch-account", [:], UUID().uuidString, "/tmp/fdhook-nobody-home.sock"),
        ] as [(String, String, [String: String], String?, String?)] {
            let result = try await run(agent, prompt: prompt, environment: environment, session: session, socket: socket)
            XCTAssertEqual(result.status, 0, "\(agent) \(prompt): \(result.err)")
            XCTAssertEqual(result.out + result.err, "", "\(agent) \(prompt) \(String(describing: socket))")
        }
        XCTAssertNil(store.accountPickRequest)
    }

    /// Garbage on stdin is not ours either.
    func testUnreadableInputIsAllowed() async throws {
        let process = Process()
        process.executableURL = try binary()
        process.arguments = ["account", "prompt-hook", "--agent", "codex"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let stdin = Pipe(), out = Pipe(), err = Pipe()
        process.standardInput = stdin; process.standardOutput = out; process.standardError = err
        try process.run()
        stdin.fileHandleForWriting.write(Data("not json".utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(out.fileHandleForReading.readDataToEndOfFile().isEmpty)
        XCTAssertTrue(err.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }
}

/// `flightdeck account …`.
final class AccountSwitchCLITests: XCTestCase {
    private func parse(_ args: String...) throws -> CLIInvocation { try CLIArguments.parse(args) }

    func testListDefaultsToSelfAndTakesJSONAnywhere() throws {
        XCTAssertEqual(try parse("account", "list").command, .accountList(session: "self"))
        let json = try parse("account", "list", "--json")
        XCTAssertEqual(json.command, .accountList(session: "self"))
        XCTAssertTrue(json.json)
        XCTAssertEqual(try parse("account", "list", "--session", "alpha").command, .accountList(session: "alpha"))
        XCTAssertEqual(try parse("account", "ls").command, .accountList(session: "self"))
    }

    func testSwitchTakesTheWholeTargetAndASession() throws {
        XCTAssertEqual(try parse("account", "switch", "work@example.com").command,
                       .accountSwitch(session: "self", target: "work@example.com"))
        XCTAssertEqual(try parse("account", "switch", "My", "Work", "--session", "abcd1234").command,
                       .accountSwitch(session: "abcd1234", target: "My Work"))
    }

    func testADashLedTargetGoesAfterTheLiteralSeparator() throws {
        XCTAssertEqual(try parse("account", "switch", "--", "-odd").command,
                       .accountSwitch(session: "self", target: "-odd"))
    }

    func testPickTakesAnOptionalSession() throws {
        XCTAssertEqual(try parse("account", "pick").command, .accountPick(session: "self"))
        XCTAssertEqual(try parse("account", "pick", "--session", "abcd1234").command, .accountPick(session: "abcd1234"))
        XCTAssertThrowsError(try parse("account", "pick", "extra"))
    }

    func testPickPrintsTheAnswerAndARefusalIsExitOne() throws {
        let tab = UUID()
        for (reply, expectedCode, expectedOut, expectedErr) in [
            (WireAccountSwitchResult(ok: true, message: "Choose an account in Flight Deck."), Int32(0),
             ["Choose an account in Flight Deck."], [String]()),
            (WireAccountSwitchResult(ok: false, message: "This tab is asleep."), Int32(1), [String](),
             ["flightdeck: This tab is asleep."]),
        ] {
            var out: [String] = [], err: [String] = []
            var code: Int32?
            let transport = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(["account", "pick"]), transport: transport,
                                   context: CLIContext(selfID: tab, cwd: "/", json: false, isTTY: false),
                                   out: { out.append($0) }, err: { err.append($0) }, finish: { code = $0 },
                                   schedule: { _, _ in })
            runner.run()
            transport.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [
                WireProject(id: UUID(), name: "p", path: "/p", sessions: [WireSession(id: tab, title: "t", agent: "grok")]),
            ]), reason: .initial))
            guard case .req(let cid, .accountPick(tab)) = transport.sent.last else { return XCTFail("\(transport.sent)") }
            transport.push(.accountSwitched(cid: cid, reply))
            XCTAssertEqual(code, expectedCode)
            XCTAssertEqual(out, expectedOut)
            XCTAssertEqual(err, expectedErr)
        }
    }

    func testMissingPiecesAreUsageErrors() {
        XCTAssertThrowsError(try parse("account"))
        XCTAssertThrowsError(try parse("account", "switch"))
        XCTAssertThrowsError(try parse("account", "frobnicate"))
        XCTAssertThrowsError(try parse("account", "list", "--bogus"))
    }

    func testListPrintsPoolsWithIndentedMembersThenUnpooledAccounts() {
        let choices = WireAccountChoices(agent: "claude", current: "a", assignedPool: "team", pools: [
            WireAccountPoolChoice(id: "team", label: "Team", isAssigned: true, members: [
                WireAccountChoice(id: "a", displayName: "First", email: "f@x.io", state: "underSoft", isCurrent: true),
                WireAccountChoice(id: "b", displayName: "Second", email: nil, state: "overHard", isCurrent: false),
            ]),
        ], accounts: [WireAccountChoice(id: "c", displayName: "Solo", email: nil, state: "unknown", isCurrent: false)])
        XCTAssertEqual(CLIOutput.accountChoices(choices), """
            Team  (pool team, assigned to this project)
              * First <f@x.io>  under soft
                Second  over hard
            No pool
                Solo  unknown
            """)
    }

    func testARefusalIsExitOneWithTheMessageOnStderrAndSuccessPrintsIt() throws {
        let tab = UUID()
        var out: [String] = [], err: [String] = []
        var code: Int32?
        func run(_ args: [String], reply: WireAccountSwitchResult) throws {
            out = []; err = []; code = nil
            let transport = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(args), transport: transport,
                                   context: CLIContext(selfID: tab, cwd: "/", json: false, isTTY: false),
                                   out: { out.append($0) }, err: { err.append($0) }, finish: { code = $0 },
                                   schedule: { _, _ in })
            runner.run()
            transport.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [
                WireProject(id: UUID(), name: "p", path: "/p", sessions: [WireSession(id: tab, title: "t", agent: "claude")]),
            ]), reason: .initial))
            guard case .req(let cid, .accountSwitch(tab, let target)) = transport.sent.last else { return XCTFail("\(transport.sent)") }
            XCTAssertEqual(target, args[2])
            transport.push(.accountSwitched(cid: cid, reply))
        }
        try run(["account", "switch", "nope"], reply: WireAccountSwitchResult(ok: false, message: "No match for nope."))
        XCTAssertEqual(code, 1)
        XCTAssertEqual(err, ["flightdeck: No match for nope."])
        XCTAssertTrue(out.isEmpty)

        try run(["account", "switch", "Second"], reply: WireAccountSwitchResult(ok: true, message: "Moving.", to: "Second"))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, ["Moving."])
    }
}
