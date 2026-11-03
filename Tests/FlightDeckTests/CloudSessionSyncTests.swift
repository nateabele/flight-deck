import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// A catalog that answers from tables, counts every call, and can hold message fetches open
/// until the test lets them go.
private final class FakeCloudCatalog: AgentCloudCatalog, @unchecked Sendable {
    private let lock = NSLock()
    /// Account id (uuidString) -> pages, in order. A page that is an Error throws.
    private var pages: [String: [Result<[CloudSessionSummary], CloudCatalogError>]] = [:]
    private var messagesBySession: [CloudSessionID: [CloudIndexedMessage]] = [:]
    private var _sessionCalls = 0
    private var _messageCalls: [(CloudSessionID, Int?)] = []
    private var inFlight = 0
    private var _maxInFlight = 0
    private var _started = 0
    private var _tokenReads: [String: Int] = [:]
    private var tokenErrors: [String: CloudCatalogError] = [:]
    private var gate: [CheckedContinuation<Void, Never>] = []
    private var gated = false
    var fetchDelay: Duration = .zero

    var sessionCalls: Int { lock.withLock { _sessionCalls } }
    var messageCalls: [(CloudSessionID, Int?)] { lock.withLock { _messageCalls } }
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    var started: Int { lock.withLock { _started } }
    /// Account id (uuidString) -> how many times its token was read.
    var tokenReads: [String: Int] { lock.withLock { _tokenReads } }

    func setTokenError(_ error: CloudCatalogError, for account: AgentAccount) {
        lock.withLock { tokenErrors[account.id.uuidString] = error }
    }

    func setPages(_ pages: [Result<[CloudSessionSummary], CloudCatalogError>], for account: AgentAccount) {
        lock.withLock { self.pages[account.id.uuidString] = pages }
    }

    func setMessages(_ messages: [CloudIndexedMessage], for id: String) {
        lock.withLock { messagesBySession[CloudSessionID(rawValue: id)] = messages }
    }

    func hold() { lock.withLock { gated = true } }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            gated = false
            defer { gate = [] }
            return gate
        }
        waiting.forEach { $0.resume() }
    }

    /// The token's value is the account's id, so the calls below know whose it is.
    func accessToken(for account: AgentAccount) throws -> CloudAccessToken {
        try lock.withLock {
            _tokenReads[account.id.uuidString, default: 0] += 1
            if let error = tokenErrors[account.id.uuidString] { throw error }
            return CloudAccessToken(value: account.id.uuidString, expiresAt: nil)
        }
    }

    func sessions(page: CloudPageToken?, token: CloudAccessToken) async throws -> CloudSessionPage {
        let (result, hasNext) = lock.withLock { () -> (Result<[CloudSessionSummary], CloudCatalogError>, Bool) in
            _sessionCalls += 1
            let list = pages[token.value] ?? [.success([])]
            let position = page.flatMap { Int($0.rawValue) } ?? 0
            return (list[position], position + 1 < list.count)
        }
        let position = page.flatMap { Int($0.rawValue) } ?? 0
        return CloudSessionPage(
            sessions: try result.get(),
            next: hasNext ? CloudPageToken(rawValue: String(position + 1)) : nil)
    }

    func messages(
        of session: CloudSessionID, token: CloudAccessToken, afterSequence: Int?
    ) async throws -> [CloudIndexedMessage] {
        let mustWait = lock.withLock { () -> Bool in
            _messageCalls.append((session, afterSequence))
            _started += 1
            inFlight += 1
            _maxInFlight = max(_maxInFlight, inFlight)
            return gated
        }
        if mustWait {
            await withCheckedContinuation { continuation in
                let stillGated = lock.withLock { () -> Bool in
                    if gated { gate.append(continuation) }
                    return gated
                }
                if !stillGated { continuation.resume() }
            }
        }
        if fetchDelay > .zero { try? await Task.sleep(for: fetchDelay) }
        return lock.withLock {
            inFlight -= 1
            return (messagesBySession[session] ?? []).filter { $0.sequence > (afterSequence ?? Int.min) }
        }
    }

    func teleportCommand(_ session: CloudSessionID, localID: UUID, flags: [String]) -> String { "" }
}

/// Lists one session per page and always names the same next cursor.
private final class StuckCatalog: AgentCloudCatalog, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }

    func accessToken(for account: AgentAccount) throws -> CloudAccessToken {
        CloudAccessToken(value: "tok", expiresAt: nil)
    }

    func sessions(page: CloudPageToken?, token: CloudAccessToken) async throws -> CloudSessionPage {
        lock.withLock { _calls += 1 }
        return CloudSessionPage(sessions: [], next: CloudPageToken(rawValue: "stuck"))
    }

    func messages(
        of session: CloudSessionID, token: CloudAccessToken, afterSequence: Int?
    ) async throws -> [CloudIndexedMessage] { [] }

    func teleportCommand(_ session: CloudSessionID, localID: UUID, flags: [String]) -> String { "" }
}

private struct FakeRemotes: GitRemoteReading {
    let remotes: [String: [String]]
    func remoteURLs(at path: String) -> [String] { remotes[path] ?? [] }
    func mainCheckout(of path: String) -> String? { nil }
}

final class CloudSessionSyncTests: XCTestCase {
    private var directory: URL!
    private var index: SQLiteSearchIndex!
    private var catalog: FakeCloudCatalog!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let work = AgentAccount(
        agent: .claude, displayName: "work@example.com",
        home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/work", isDirectory: true))

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-session-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        index = try SQLiteSearchIndex(at: directory.appendingPathComponent("index.sqlite"))
        catalog = FakeCloudCatalog()
    }

    override func tearDownWithError() throws {
        index = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func summary(
        _ id: String, title: String = "Fix the parser", repo: String? = "orchard/beacon",
        updated: TimeInterval = 0
    ) -> CloudSessionSummary {
        CloudSessionSummary(
            id: CloudSessionID(rawValue: id), title: title, repo: repo, branch: "main",
            baseRevision: nil, state: .idle, createdAt: t0,
            updatedAt: t0.addingTimeInterval(updated), origin: nil)
    }

    private func message(_ sequence: Int, _ text: String) -> CloudIndexedMessage {
        CloudIndexedMessage(sequence: sequence, role: .user, text: text, timestamp: t0)
    }

    private func makeSync(
        accounts: [AgentAccount]? = nil,
        known: [String] = [], remotes: [String: [String]] = [:], sidebar: [String] = []
    ) -> CloudSessionSync {
        let projects = KnownProjects(directory: directory)
        for path in known { projects.record(path, at: t0) }
        let registry = CheckoutRegistry(
            known: projects, git: FakeRemotes(remotes: remotes), transcriptCWDs: { [] })
        let syncAccounts = (accounts ?? [work]).map {
            CloudSyncAccount(id: $0.id.uuidString, displayName: $0.displayName, account: $0)
        }
        let now = t0.addingTimeInterval(1_000)
        return CloudSessionSync(
            catalog: catalog, index: index, registry: registry,
            accounts: { syncAccounts }, sidebar: { sidebar }, now: { now })
    }

    /// Titles are searchable by name as soon as the listing lands, before any message text
    /// has been fetched.
    func testTitlesLandBeforeText() async throws {
        catalog.setPages([.success([summary("cse_a", title: "Teach the parser commas")])], for: work)
        catalog.setMessages([message(1, "commas please")], for: "cse_a")
        catalog.hold()
        let sync = makeSync()

        let running = Task { await sync.syncOnce() }
        let deadline = Date().addingTimeInterval(5)
        while catalog.started == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(catalog.started, 1, "the message fetch never started")

        let names = try index.conversationNames()
        XCTAssertEqual(names["cse_a"]?.name, "Teach the parser commas")
        XCTAssertEqual(try index.cloudSessions().first?.lastSequence, nil, "no text may land before the gate opens")

        catalog.release()
        await running.value
        XCTAssertEqual(try index.cloudSessions().first?.lastSequence, 1)
        XCTAssertEqual(try index.search("commas", projects: [], limit: 10).count, 1)
    }

    /// A listing cut short by an error proves nothing about what is gone, so nothing is
    /// deleted; the account is marked stale.
    func testPartialListingDeletesNothing() async throws {
        catalog.setPages([.success([summary("cse_old")])], for: work)
        let sync = makeSync()
        await sync.syncOnce()
        XCTAssertEqual(try index.cloudSessions().map(\.summary.id.rawValue), ["cse_old"])

        catalog.setPages([.success([summary("cse_new", updated: 10)]), .failure(.unauthorized)], for: work)
        await sync.syncOnce()

        XCTAssertEqual(
            Set(try index.cloudSessions().map(\.summary.id.rawValue)), ["cse_old", "cse_new"])
        let states = await sync.states
        XCTAssertEqual(states[work.id.uuidString], .tokenStale)

        // A complete listing does delete what it no longer names.
        catalog.setPages([.success([summary("cse_new", updated: 10)])], for: work)
        await sync.syncOnce()
        XCTAssertEqual(try index.cloudSessions().map(\.summary.id.rawValue), ["cse_new"])
        let after = await sync.states
        XCTAssertEqual(after[work.id.uuidString], .ok(t0.addingTimeInterval(1_000)))
    }

    /// A listing whose server repeats its cursor stops, and counts as incomplete.
    func testRepeatedListingCursorStopsPaging() async throws {
        let stuck = StuckCatalog()
        let sync = CloudSessionSync(
            catalog: stuck, index: index,
            registry: CheckoutRegistry(
                known: KnownProjects(directory: directory), git: FakeRemotes(remotes: [:]), transcriptCWDs: { [] }),
            accounts: { [CloudSyncAccount(id: "w", displayName: "w", account: self.work)] },
            sidebar: { [] })
        await sync.syncOnce()
        XCTAssertEqual(stuck.calls, 2)
        let states = await sync.states
        XCTAssertEqual(states["w"], .failed(String(describing: CloudCatalogError.decoding("repeated cursor"))))
    }

    func testErrorsMapToStates() async throws {
        let other = AgentAccount(
            agent: .claude, displayName: "home@example.com",
            home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/home", isDirectory: true))
        let third = AgentAccount(
            agent: .claude, displayName: "third@example.com",
            home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/third", isDirectory: true))
        catalog.setPages([.failure(.tokenMissing)], for: work)
        catalog.setPages([.failure(.tokenExpired)], for: other)
        catalog.setPages([.failure(.http(500))], for: third)
        let sync = makeSync(accounts: [work, other, third])
        await sync.syncOnce()

        let states = await sync.states
        XCTAssertEqual(states[work.id.uuidString], .needsSignIn)
        XCTAssertEqual(states[other.id.uuidString], .tokenStale)
        XCTAssertEqual(states[third.id.uuidString], .failed(String(describing: CloudCatalogError.http(500))))
        let status = await sync.status
        XCTAssertEqual(status, CloudSyncStatus(synced: nil, problems: [
            .needsSignIn(displayName: "work@example.com"), .loginExpired(displayName: "home@example.com"),
        ]), "every account in an error state is named; a plain failure is not")
    }

    /// A session whose `updatedAt` has not moved is not asked for its messages again, even
    /// when its last fetch returned nothing.
    func testUnchangedSessionsAreNotRefetched() async throws {
        catalog.setPages([.success([summary("cse_a"), summary("cse_empty", updated: -5)])], for: work)
        catalog.setMessages([message(1, "hello"), message(2, "again")], for: "cse_a")
        let sync = makeSync()
        await sync.syncOnce()
        XCTAssertEqual(catalog.messageCalls.count, 2)

        await sync.syncOnce()
        XCTAssertEqual(catalog.messageCalls.count, 2, "nothing changed, so nothing is refetched")

        // A newer updatedAt fetches again, past the stored sequence.
        catalog.setPages([.success([summary("cse_a", updated: 60), summary("cse_empty", updated: -5)])], for: work)
        catalog.setMessages([message(1, "hello"), message(2, "again"), message(3, "more")], for: "cse_a")
        await sync.syncOnce()
        let calls = catalog.messageCalls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.last?.0.rawValue, "cse_a")
        XCTAssertEqual(calls.last?.1, 2)
        XCTAssertEqual(try index.cloudSessions().first { $0.summary.id.rawValue == "cse_a" }?.lastSequence, 3)
        let status = await sync.status
        XCTAssertEqual(status, CloudSyncStatus(synced: t0.addingTimeInterval(1_000)))
    }

    func testAtMostTwoEventFetchesInFlight() async throws {
        let sessions = (0..<8).map { summary("cse_\($0)", updated: TimeInterval($0)) }
        catalog.setPages([.success(sessions)], for: work)
        catalog.fetchDelay = .milliseconds(20)
        let sync = makeSync()
        await sync.syncOnce()

        XCTAssertEqual(catalog.messageCalls.count, 8)
        XCTAssertEqual(catalog.maxInFlight, 2)
        XCTAssertEqual(
            catalog.messageCalls.prefix(2).map(\.0.rawValue).sorted(), ["cse_6", "cse_7"],
            "newest first")
    }

    /// Searching — the index directly and the overlay's model — never reaches the catalog.
    ///
    /// The model is given its name candidates the way `AppDelegate.presentSearch` gives them,
    /// from the index alone: `SearchRanker` shows a cloud session's text only when the session
    /// is itself a candidate, so a model with none would find nothing and prove nothing. The
    /// query is a word only the message text holds, so the hit has to come through the text path.
    @MainActor
    func testSearchNeverCallsCatalog() async throws {
        catalog.setPages([.success([summary("cse_a", title: "Commas")])], for: work)
        catalog.setMessages([message(1, "the parser drops commas")], for: "cse_a")
        let sync = makeSync()
        await sync.syncOnce()
        let before = (catalog.sessionCalls, catalog.messageCalls.count)

        XCTAssertEqual(try index.search("parser", projects: [], limit: 10).count, 1)
        let model = SearchModel(index: index, projects: { [] })
        model.candidatesChanged(SearchCandidates.build(
            repos: [], conversations: try index.conversationNames(), cloud: try index.cloudSessions(),
            modified: { _ in .distantPast }))
        model.open()
        model.query = "parser"
        try await Task.sleep(for: SearchModel.transcriptDebounce * 4)
        XCTAssertTrue(
            model.results.contains { $0.conversationID == "cse_a" && $0.snippet != nil },
            "the cloud session's text hit: \(model.results.map(\.title))")

        XCTAssertEqual(catalog.sessionCalls, before.0)
        XCTAssertEqual(catalog.messageCalls.count, before.1)
    }

    func testProjectPathAssignedFromRegistry() async throws {
        let checkout = directory.appendingPathComponent("beacon", isDirectory: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        catalog.setPages([.success([summary("cse_a"), summary("cse_b", repo: "someone/else")])], for: work)
        let sync = makeSync(
            known: [checkout.path],
            remotes: [checkout.path: ["git@github.com:Orchard/beacon.git"]])
        await sync.syncOnce()

        let stored = Dictionary(uniqueKeysWithValues: try index.cloudSessions().map { ($0.summary.id.rawValue, $0) })
        XCTAssertEqual(stored["cse_a"]?.projectPath, checkout.path)
        XCTAssertNil(stored["cse_b"]?.projectPath)
    }

    /// Nudging does nothing until the loop has started, and nothing when the last sync is
    /// recent.
    func testNudgeRespectsStartAndAge() async throws {
        catalog.setPages([.success([summary("cse_a")])], for: work)
        let sync = makeSync()
        await sync.nudge(ifOlderThan: .seconds(60))
        await sync.waitForIdle()
        XCTAssertEqual(catalog.sessionCalls, 0, "a nudge before start must not sync")

        await sync.syncOnce()
        XCTAssertEqual(catalog.sessionCalls, 1)
        await sync.start(interval: .seconds(3_600))
        await sync.waitForIdle()
        XCTAssertEqual(catalog.sessionCalls, 2, "start syncs at once")
        await sync.nudge(ifOlderThan: .seconds(60))
        await sync.waitForIdle()
        XCTAssertEqual(catalog.sessionCalls, 2, "the clock has not moved, so the nudge is skipped")
        await sync.stop()
    }

    // MARK: - Hardening

    /// Mutable from the test, read by the sync's `accounts` closure.
    private final class AccountList: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: [CloudSyncAccount]
        init(_ value: [CloudSyncAccount]) { _value = value }
        var value: [CloudSyncAccount] {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private func makeSync(accounts: AccountList) -> CloudSessionSync {
        let registry = CheckoutRegistry(
            known: KnownProjects(directory: directory), git: FakeRemotes(remotes: [:]), transcriptCWDs: { [] })
        let now = t0.addingTimeInterval(1_000)
        return CloudSessionSync(
            catalog: catalog, index: index, registry: registry,
            accounts: { accounts.value }, sidebar: { [] }, now: { now })
    }

    private func syncAccount(_ account: AgentAccount, id: String? = nil) -> CloudSyncAccount {
        CloudSyncAccount(id: id ?? account.id.uuidString, displayName: account.displayName, account: account)
    }

    private var home: AgentAccount {
        AgentAccount(
            agent: .claude, displayName: "home@example.com",
            home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/home", isDirectory: true))
    }

    /// H6. An account removed from Preferences: once every remaining account has listed in
    /// full, the sessions only it owned are gone; one it shared stays.
    func testRemovedAccountsSessionsAreDeletedAfterACompleteSync() async throws {
        let home = home
        catalog.setPages([.success([summary("cse_w"), summary("cse_shared")])], for: work)
        catalog.setPages([.success([summary("cse_h"), summary("cse_shared")])], for: home)
        let accounts = AccountList([syncAccount(work), syncAccount(home)])
        let sync = makeSync(accounts: accounts)
        await sync.syncOnce()
        XCTAssertEqual(Set(try index.cloudSessions().map(\.summary.id.rawValue)), ["cse_w", "cse_h", "cse_shared"])

        accounts.value = [syncAccount(work)]
        await sync.syncOnce()

        let stored = try index.cloudSessions()
        XCTAssertEqual(Set(stored.map(\.summary.id.rawValue)), ["cse_w", "cse_shared"])
        XCTAssertEqual(stored.first { $0.summary.id.rawValue == "cse_shared" }?.owners, [work.id.uuidString])
    }

    /// H6. A sync that did not list every account proves nothing about the departed one.
    func testPartialSyncDeletesNothingOfARemovedAccount() async throws {
        let home = home
        catalog.setPages([.success([summary("cse_w")])], for: work)
        catalog.setPages([.success([summary("cse_h")])], for: home)
        let accounts = AccountList([syncAccount(work), syncAccount(home)])
        let sync = makeSync(accounts: accounts)
        await sync.syncOnce()

        accounts.value = [syncAccount(work)]
        catalog.setPages([.success([summary("cse_w")]), .failure(.http(500))], for: work)
        await sync.syncOnce()

        XCTAssertEqual(Set(try index.cloudSessions().map(\.summary.id.rawValue)), ["cse_w", "cse_h"])
    }

    /// H6. The built-in home gained an account record: its owner key moved from
    /// `builtin:claude` to the record's uuid, and the old key is retired.
    func testReKeyedOwnerIsRetired() async throws {
        catalog.setPages([.success([summary("cse_w")])], for: work)
        let accounts = AccountList([syncAccount(work, id: CloudSyncAccount.builtInID)])
        let sync = makeSync(accounts: accounts)
        await sync.syncOnce()
        XCTAssertEqual(try index.cloudSessions().first?.owners, [CloudSyncAccount.builtInID])

        accounts.value = [syncAccount(work)]
        await sync.syncOnce()

        XCTAssertEqual(try index.cloudSessions().first?.owners, [work.id.uuidString])
    }

    /// H5. An expired login and a missing one say different things.
    func testFooterDistinguishesStaleLoginFromMissingOne() async {
        XCTAssertEqual(
            CloudSyncStatus(problems: [.needsSignIn(displayName: "work@example.com")]).footerText(),
            "Cloud: work@example.com needs sign-in")
        XCTAssertEqual(
            CloudSyncStatus(problems: [.loginExpired(displayName: "work@example.com")]).footerText(),
            "Cloud: work@example.com login expired — open a work@example.com tab to refresh")

        catalog.setPages([.failure(.tokenExpired)], for: work)
        let sync = makeSync()
        await sync.syncOnce()
        let status = await sync.status
        XCTAssertEqual(status, CloudSyncStatus(problems: [.loginExpired(displayName: "work@example.com")]))
    }

    /// M9. After each pass the accounts whose listing completed are reported, so a teleport
    /// can run as an owner that is actually signed in.
    func testReportsTheOwnersWhoseListingSucceeded() async {
        let home = AgentAccount(
            agent: .claude, displayName: "home@example.com",
            home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/home", isDirectory: true))
        catalog.setPages([.success([summary("cse_a")])], for: work)
        catalog.setTokenError(.tokenExpired, for: home)
        final class Box: @unchecked Sendable { var owners: [Set<String>] = [] }
        let box = Box()
        let registry = CheckoutRegistry(
            known: KnownProjects(directory: directory), git: FakeRemotes(remotes: [:]), transcriptCWDs: { [] })
        let accounts = [work, home].map { CloudSyncAccount(id: $0.id.uuidString, displayName: $0.displayName, account: $0) }
        let sync = CloudSessionSync(
            catalog: catalog, index: index, registry: registry, accounts: { accounts }, sidebar: { [] },
            onOwners: { box.owners.append($0) })

        await sync.syncOnce()

        XCTAssertEqual(box.owners, [[work.id.uuidString]])
    }

    /// C1. Each read of a token runs `/usr/bin/security`, so one pass reads each account's token
    /// once — however many listing pages and message fetches it makes with it.
    func testReadsEachAccountsTokenOncePerPass() async throws {
        let home = AgentAccount(
            agent: .claude, displayName: "home@example.com",
            home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/home", isDirectory: true))
        catalog.setPages([.success([summary("cse_a")]), .success([summary("cse_b")])], for: work)
        catalog.setPages([.success([summary("cse_c")])], for: home)
        for id in ["cse_a", "cse_b", "cse_c"] { catalog.setMessages([message(1, "text")], for: id) }
        let sync = makeSync(accounts: [work, home])

        await sync.syncOnce()
        XCTAssertEqual(catalog.sessionCalls, 3)
        XCTAssertEqual(catalog.messageCalls.count, 3)
        XCTAssertEqual(catalog.tokenReads, [work.id.uuidString: 1, home.id.uuidString: 1])

        await sync.syncOnce()
        XCTAssertEqual(catalog.tokenReads, [work.id.uuidString: 2, home.id.uuidString: 2])
    }

    /// C1. A keychain that refuses the read is its own account state, named in the footer; the
    /// listing is never asked for without a token.
    func testKeychainRefusalIsShownInTheFooter() async {
        XCTAssertEqual(
            CloudSyncStatus(problems: [.keychainDenied(displayName: "work@example.com")]).footerText(),
            "Cloud: work@example.com — keychain access denied")

        catalog.setTokenError(.keychainDenied, for: work)
        let sync = makeSync()
        await sync.syncOnce()
        let states = await sync.states
        XCTAssertEqual(states[work.id.uuidString], .keychainDenied)
        let status = await sync.status
        XCTAssertEqual(status, CloudSyncStatus(problems: [.keychainDenied(displayName: "work@example.com")]))
        XCTAssertEqual(catalog.sessionCalls, 0)
    }

    // MARK: - R2: the built-in home without a login, and a footer that names only the trouble

    private let builtIn = AgentAccount(
        agent: .claude, displayName: "Default",
        home: URL(fileURLWithPath: "/tmp/fd-cloud-sync-tests/builtin", isDirectory: true))

    /// `work` under its uuid, the built-in home under `builtin:claude`, as `CloudSyncAccount.claude`
    /// keys them.
    private func makeSync(withBuiltIn others: [AgentAccount]) -> CloudSessionSync {
        let accounts = others.map { CloudSyncAccount(id: $0.id.uuidString, displayName: $0.displayName, account: $0) }
            + [CloudSyncAccount(id: CloudSyncAccount.builtInID, displayName: "Default", account: builtIn)]
        let registry = CheckoutRegistry(
            known: KnownProjects(directory: directory), git: FakeRemotes(remotes: [:]), transcriptCWDs: { [] })
        let now = t0.addingTimeInterval(1_000)
        return CloudSessionSync(
            catalog: catalog, index: index, registry: registry, accounts: { accounts }, sidebar: { [] }, now: { now })
    }

    /// Logged out of `~/.claude` while `work` is signed in: quiet. Not in the footer, not an
    /// owner, and a complete listing of nothing — so a departed owner is still retired.
    func testABuiltInHomeWithoutALoginBesideAnotherAccountIsQuiet() async throws {
        try index.upsertCloudSessions([summary("cse_departed")], account: "gone", listedAt: t0)
        catalog.setPages([.success([summary("cse_a")])], for: work)
        catalog.setTokenError(.tokenMissing, for: builtIn)
        let sync = makeSync(withBuiltIn: [work])

        await sync.syncOnce()

        let states = await sync.states
        XCTAssertEqual(states[CloudSyncAccount.builtInID], .notSignedIn)
        let status = await sync.status
        XCTAssertEqual(status, CloudSyncStatus(synced: t0.addingTimeInterval(1_000)), "no sign-in nag")
        let owners = await sync.listedOwners
        XCTAssertEqual(owners, [work.id.uuidString])
        XCTAssertEqual(try index.cloudSessions().map(\.summary.id.rawValue), ["cse_a"],
                       "complete: the departed owner's session is retired")
    }

    /// The built-in home is the only Claude account: no login there is worth saying.
    func testABuiltInHomeWithoutALoginThatIsTheOnlyAccountNeedsSignIn() async {
        catalog.setTokenError(.tokenMissing, for: builtIn)
        let sync = makeSync(withBuiltIn: [])

        await sync.syncOnce()

        let states = await sync.states
        XCTAssertEqual(states[CloudSyncAccount.builtInID], .needsSignIn)
        let status = await sync.status
        XCTAssertEqual(status, CloudSyncStatus(problems: [.needsSignIn(displayName: "Default")]))
    }

    /// Only a MISSING login is quiet. A stale or unreadable one on the built-in home is a login
    /// the user has, and still shows — beside `work`'s sync, not instead of it.
    func testABuiltInHomesStaleOrRefusedLoginStillShows() async {
        for (error, problem) in [
            (CloudCatalogError.tokenExpired, CloudAccountProblem.loginExpired(displayName: "Default")),
            (.unauthorized, .loginExpired(displayName: "Default")),
            (.keychainDenied, .keychainDenied(displayName: "Default")),
        ] {
            catalog = FakeCloudCatalog()
            catalog.setPages([.success([summary("cse_a")])], for: work)
            if error == .unauthorized {
                catalog.setPages([.failure(.unauthorized)], for: builtIn)
            } else {
                catalog.setTokenError(error, for: builtIn)
            }
            let sync = makeSync(withBuiltIn: [work])

            await sync.syncOnce()

            let status = await sync.status
            XCTAssertEqual(status, CloudSyncStatus(synced: t0.addingTimeInterval(1_000), problems: [problem]), "\(error)")
            XCTAssertEqual(
                status?.footerText(relativeTo: t0.addingTimeInterval(1_000)),
                "Cloud: synced now · \(problem.text)", "\(error)")
        }
    }

    /// Written off the main thread by the probe below.
    private final class ThreadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _onMain: [Bool] = []
        var onMain: [Bool] { lock.withLock { _onMain } }
        func record() { lock.withLock { _onMain.append(Thread.isMainThread) } }
    }

    /// H4. Only the snapshot of `liveAccounts` is taken on the main actor; the file reads
    /// behind the built-in home happen off it, even when the caller is on the main actor.
    @MainActor
    func testAccountEnumerationReadsFilesOffTheMainActor() async {
        let log = ThreadLog()
        let live = [work]
        let source = CloudSyncAccount.source(
            live: { MainActor.assertIsolated(); return live },
            builtInExists: { _ in log.record(); return false })

        let accounts = await source()

        XCTAssertEqual(accounts.map(\.id), [work.id.uuidString])
        XCTAssertEqual(log.onMain, [false])
    }

    func testAccountsAreLiveClaudeAccountsPlusTheBuiltInHome() {
        let codex = AgentAccount(agent: .codex, displayName: "c", home: URL(fileURLWithPath: "/tmp/c"))
        let removed = AgentAccount(
            agent: .claude, displayName: "gone", home: URL(fileURLWithPath: "/tmp/gone"), removedAt: t0)
        let builtIn = AgentID.claude.builtInHome

        let listed = CloudSyncAccount.claude(live: [work, codex, removed], builtInExists: { $0 == builtIn })
        XCTAssertEqual(listed.map(\.id), [work.id.uuidString, "builtin:claude"])
        XCTAssertEqual(listed.last?.account.home, builtIn)

        let none = CloudSyncAccount.claude(live: [], builtInExists: { _ in false })
        XCTAssertTrue(none.isEmpty)

        let named = AgentAccount(agent: .claude, displayName: "me", home: builtIn)
        XCTAssertEqual(
            CloudSyncAccount.claude(live: [named], builtInExists: { _ in true }).map(\.id),
            [named.id.uuidString], "an account record for the built-in home is not listed twice")
    }
}
