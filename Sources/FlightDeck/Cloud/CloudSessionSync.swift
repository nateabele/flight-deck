import Foundation
import IntakeKit
import OSLog

/// One Claude account whose cloud sessions are synced.
struct CloudSyncAccount: Sendable {
    /// The owner key the index records: `AgentAccount.id.uuidString`, or `"builtin:claude"`
    /// for the built-in home when no account record names it.
    let id: String
    let displayName: String
    let account: AgentAccount

    static let builtInID = "builtin:claude"

    /// The sync's `accounts` source. Only `live` runs on the main actor, and it should be a
    /// copy (`preferences.liveAccounts`); the enumeration — which stats the built-in home and
    /// parses `~/.claude.json` for its email — runs after, off it, so a ⌘K nudge never waits
    /// on the disk.
    static func source(
        live: @escaping @MainActor @Sendable () -> [AgentAccount],
        builtInExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> @Sendable () async -> [CloudSyncAccount] {
        {
            let snapshot = await MainActor.run { live() }
            return claude(live: snapshot, builtInExists: builtInExists)
        }
    }

    /// Every live Claude account, plus the built-in `~/.claude` home — the same enumeration
    /// `ModelListTargets` makes. The built-in home is left out when an account record already
    /// names it (it would be listed twice under two owner keys) and when it does not exist
    /// (no Claude login on this Mac, so nothing to sync and no sign-in to nag about).
    static func claude(
        live: [AgentAccount],
        builtInExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> [CloudSyncAccount] {
        let mine = live.filter { $0.agent == .claude && !$0.isRemoved }
        var accounts = mine.map { CloudSyncAccount(id: $0.id.uuidString, displayName: $0.displayName, account: $0) }
        let home = AgentID.claude.builtInHome
        if !mine.contains(where: \.isBuiltIn), builtInExists(home) {
            let name = AccountDirectory.identity(atHome: home, agent: .claude)?.email ?? "Default"
            accounts.append(CloudSyncAccount(
                id: builtInID, displayName: name,
                account: AgentAccount(agent: .claude, displayName: name, home: home)))
        }
        return accounts
    }
}

enum CloudAccountState: Equatable, Sendable {
    /// The last listing completed at this time.
    case ok(Date)
    /// No token in the keychain for this account.
    case needsSignIn
    /// The built-in `~/.claude` home has no login while other Claude accounts exist: plenty of
    /// people never sign in there. Quiet — not in the footer, never an owner to teleport as —
    /// and counted as a complete listing of nothing.
    case notSignedIn
    /// A token exists but is expired or refused; the CLI refreshes it on its next run.
    case tokenStale
    /// The keychain would not hand the token over.
    case keychainDenied
    case failed(String)
}

/// One account the ⌘K footer has to name.
enum CloudAccountProblem: Equatable, Sendable {
    /// No token at all: the user has to log in.
    case needsSignIn(displayName: String)
    /// A token that is expired or refused: running claude as that account refreshes it.
    case loginExpired(displayName: String)
    /// The keychain refused to read the account's token.
    case keychainDenied(displayName: String)

    var text: String {
        switch self {
        case .needsSignIn(let name): "\(name) needs sign-in"
        case .loginExpired(let name): "\(name) login expired — open a \(name) tab to refresh"
        case .keychainDenied(let name): "\(name) — keychain access denied"
        }
    }
}

/// What the ⌘K footer says about the cloud: when the accounts that are fine last synced, and
/// each account that needs attention. nil (from `CloudSessionSync.status`) hides it.
struct CloudSyncStatus: Equatable, Sendable {
    /// When a sync last completed with at least one account listed in full.
    var synced: Date?
    /// The accounts in an error state, in account order.
    var problems: [CloudAccountProblem] = []

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        return formatter
    }()

    /// "Cloud: synced 3 minutes ago", "Cloud: work@example.com needs sign-in", or both at once:
    /// "Cloud: synced 3 minutes ago · work@example.com login expired — open a work@example.com
    /// tab to refresh". One account's trouble never hides that the others are syncing.
    func footerText(relativeTo now: Date = Date()) -> String {
        let synced = synced.map { "synced \(Self.relative.localizedString(for: $0, relativeTo: now))" }
        return "Cloud: " + ([synced].compactMap { $0 } + problems.map(\.text)).joined(separator: " · ")
    }
}

/// **The only network path into search.** Pulls every Claude account's Claude Code Web
/// sessions into the index on a timer: listing first, so titles are searchable at once, then
/// the text of sessions that changed since their last fetch. Search reads only the index.
///
/// One sync runs at a time; `syncOnce`, the loop and `nudge` all join the one in flight.
actor CloudSessionSync {
    /// Message fetches in flight per account. The events endpoint pages 500 at a time, so
    /// two is enough to keep the first sync of a long history moving without a burst.
    static let fetchWindow = 2

    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "cloud-sync")

    private let catalog: AgentCloudCatalog
    private let index: SearchIndex
    private let registry: CheckoutRegistry
    private let accounts: @Sendable () async -> [CloudSyncAccount]
    private let sidebar: @Sendable () async -> [String]
    private let now: @Sendable () -> Date
    private let onUpdate: @Sendable (CloudSyncStatus?) async -> Void
    private let onOwners: @Sendable (Set<String>) async -> Void

    private(set) var states: [String: CloudAccountState] = [:]
    /// When a sync last completed with at least one account listed in full.
    private(set) var lastSync: Date?
    /// When a sync last started, whatever its outcome — what `nudge` ages against, so a
    /// failing account is not retried on every ⌘K.
    private var lastAttempt: Date?
    /// The accounts the last sync saw, in order: what `status` names.
    private var lastAccounts: [CloudSyncAccount] = []
    private var inFlight: Task<Void, Never>?
    private var loop: Task<Void, Never>?

    init(
        catalog: AgentCloudCatalog,
        index: SearchIndex,
        registry: CheckoutRegistry,
        accounts: @escaping @Sendable () async -> [CloudSyncAccount],
        sidebar: @escaping @Sendable () async -> [String],
        now: @escaping @Sendable () -> Date = { Date() },
        onUpdate: @escaping @Sendable (CloudSyncStatus?) async -> Void = { _ in },
        onOwners: @escaping @Sendable (Set<String>) async -> Void = { _ in }
    ) {
        self.catalog = catalog
        self.index = index
        self.registry = registry
        self.accounts = accounts
        self.sidebar = sidebar
        self.now = now
        self.onUpdate = onUpdate
        self.onOwners = onOwners
    }

    /// The footer: the last good sync, beside every account whose login needs attention; nil
    /// when there is neither (no Claude accounts, or nothing synced yet).
    var status: CloudSyncStatus? {
        let problems = lastAccounts.compactMap { account -> CloudAccountProblem? in
            switch states[account.id] {
            case .needsSignIn?: .needsSignIn(displayName: account.displayName)
            case .tokenStale?: .loginExpired(displayName: account.displayName)
            case .keychainDenied?: .keychainDenied(displayName: account.displayName)
            default: nil
            }
        }
        guard !lastAccounts.isEmpty, lastSync != nil || !problems.isEmpty else { return nil }
        return CloudSyncStatus(synced: lastSync, problems: problems)
    }

    /// The accounts whose last listing completed: the owners a teleport can run as.
    var listedOwners: Set<String> {
        Set(states.compactMap { key, state in if case .ok = state { key } else { nil } })
    }

    // MARK: - Scheduling

    /// Runs a sync now, or waits for the one already running.
    func syncOnce() async {
        await begin().value
    }

    /// Syncs at once, then every `interval` until `stop`. A second call is a no-op.
    func start(interval: Duration = .seconds(300)) {
        guard loop == nil else { return }
        let first = begin()
        loop = Task { [weak self] in
            await first.value
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.syncOnce()
            }
        }
    }

    /// Starts a sync if the last one began more than `age` ago. Returns at once. Does nothing
    /// before `start`: the launch backfill owns the first seconds of the index.
    func nudge(ifOlderThan age: Duration = .seconds(60)) {
        guard loop != nil, inFlight == nil else { return }
        if let lastAttempt, now().timeIntervalSince(lastAttempt) < age.seconds { return }
        _ = begin()
    }

    /// Cancels the loop and any sync in flight. For app quit.
    func stop() {
        loop?.cancel()
        loop = nil
        inFlight?.cancel()
    }

    /// Returns once no sync is running. For tests.
    func waitForIdle() async {
        while let task = inFlight { await task.value }
    }

    private func begin() -> Task<Void, Never> {
        if let inFlight { return inFlight }
        let task = Task { await self.perform() }
        inFlight = task
        return task
    }

    // MARK: - The sync

    private func perform() async {
        defer { inFlight = nil }
        lastAttempt = now()
        let accounts = await accounts()
        lastAccounts = accounts
        states = states.filter { key, _ in accounts.contains { $0.id == key } }

        // 1. Listings. Titles become searchable here, before any text is fetched.
        var listed: [String: [CloudSessionSummary]] = [:]
        // Each account's token, read once for the whole pass: a read runs `/usr/bin/security`.
        var tokens: [String: CloudAccessToken] = [:]
        var allComplete = true
        for account in accounts {
            if Task.isCancelled { return }
            let (sessions, token, complete) = await list(account, among: accounts)
            listed[account.id] = sessions
            tokens[account.id] = token
            if !complete { allComplete = false }
        }
        // A quiet built-in home is complete but synced nothing: it does not make the footer
        // say "synced".
        let anyComplete = accounts.contains { if case .ok? = states[$0.id] { true } else { false } }
        // Every account listed in full, so an owner that is none of them — removed, or
        // re-keyed between its uuid and `builtin:claude` — owns nothing any more. Not with no
        // accounts at all: that is as likely preferences not loaded yet as every login gone.
        if allComplete, !accounts.isEmpty, !Task.isCancelled {
            do {
                try index.retainCloudOwners(Set(accounts.map(\.id)))
            } catch {
                Self.logger.error("retiring departed cloud owners failed: \(String(describing: error), privacy: .public)")
            }
        }

        // 2. Which local checkout each session's repo lives in.
        await registry.refresh()
        let sidebar = await sidebar()
        var stored = Dictionary(
            ((try? index.cloudSessions()) ?? []).map { ($0.summary.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for session in stored.values {
            var path: String?
            if let repo = session.summary.repo { path = await registry.checkout(forRepo: repo, sidebar: sidebar) }
            if path != session.projectPath { try? index.setCloudProjectPath(path, for: session.summary.id) }
        }
        stored = Dictionary(
            ((try? index.cloudSessions()) ?? []).map { ($0.summary.id, $0) },
            uniquingKeysWith: { first, _ in first })

        // 3. Text, for sessions changed since their last fetch. A session two accounts share
        //    is fetched once, by the first account that listed it.
        var claimed = Set<CloudSessionID>()
        for account in accounts {
            if Task.isCancelled { return }
            guard let token = tokens[account.id] else { continue }
            let due = (listed[account.id] ?? [])
                .filter { summary in
                    guard !claimed.contains(summary.id), let session = stored[summary.id] else { return false }
                    return session.textAsOf.map { summary.updatedAt > $0 } ?? true
                }
                .sorted { $0.updatedAt > $1.updatedAt }
            claimed.formUnion(due.map(\.id))
            await fetchText(due, token: token, stored: stored)
        }

        if anyComplete { lastSync = now() }
        await onUpdate(status)
        await onOwners(listedOwners)
    }

    /// Every page of one account's listing, upserted as it arrives, the token it was read
    /// with (nil when none could be read), and whether that was all of it. Ownership is only
    /// reconciled (and orphans deleted) when every page succeeded.
    private func list(
        _ account: CloudSyncAccount, among accounts: [CloudSyncAccount]
    ) async -> (sessions: [CloudSessionSummary], token: CloudAccessToken?, complete: Bool) {
        var sessions: [CloudSessionSummary] = []
        var token: CloudAccessToken?
        var page: CloudPageToken?
        var pages = 0
        do {
            let read = try catalog.accessToken(for: account.account)
            token = read
            repeat {
                let answer = try await catalog.sessions(page: page, token: read)
                try index.upsertCloudSessions(answer.sessions, account: account.id, listedAt: now())
                sessions += answer.sessions
                pages += 1
                page = try CloudPageToken.advance(from: page, to: answer.next, pages: pages)
            } while page != nil && !Task.isCancelled
            guard !Task.isCancelled else { return (sessions, token, false) }
            try index.finishCloudListing(account: account.id, listed: Set(sessions.map(\.id)))
            states[account.id] = .ok(now())
            return (sessions, token, true)
        } catch CloudCatalogError.tokenMissing where account.id == CloudSyncAccount.builtInID && accounts.count > 1 {
            // Logged out of `~/.claude` while signed in elsewhere: nothing to list, nothing to nag.
            states[account.id] = .notSignedIn
            do {
                try index.finishCloudListing(account: account.id, listed: [])
                return (sessions, nil, true)
            } catch {
                return (sessions, nil, false)
            }
        } catch {
            states[account.id] = Self.state(for: error)
            Self.logger.notice("cloud listing for \(account.displayName, privacy: .private) stopped: \(String(describing: error), privacy: .public)")
            return (sessions, token, false)
        }
    }

    /// Messages past each session's stored sequence, newest session first, at most
    /// `fetchWindow` at a time. A fetch that finds nothing new still records `textAsOf`, so the
    /// session is not asked again until it changes.
    private func fetchText(
        _ due: [CloudSessionSummary], token: CloudAccessToken,
        stored: [CloudSessionID: StoredCloudSession]
    ) async {
        let catalog = self.catalog
        await withTaskGroup(of: (CloudSessionSummary, [CloudIndexedMessage]?).self) { group in
            var pending = due[...]
            func fetch(_ summary: CloudSessionSummary) {
                let after = stored[summary.id]?.lastSequence
                group.addTask {
                    (summary, try? await catalog.messages(of: summary.id, token: token, afterSequence: after))
                }
            }
            for _ in 0..<Self.fetchWindow {
                guard let next = pending.popFirst() else { break }
                fetch(next)
            }
            while let (summary, messages) = await group.next() {
                if let messages {
                    let previous = stored[summary.id]?.lastSequence
                    // No sequence yet and nothing fetched: -1 sorts before any real sequence,
                    // so the next fetch (`afterSequence: -1`) still asks for everything.
                    let last = messages.map(\.sequence).max().map { max($0, previous ?? $0) } ?? previous ?? -1
                    try? index.ingestCloudMessages(
                        messages, for: summary.id, lastSequence: last, textAsOf: summary.updatedAt)
                }
                if Task.isCancelled { group.cancelAll(); continue }
                if let next = pending.popFirst() { fetch(next) }
            }
        }
    }

    static func state(for error: Error) -> CloudAccountState {
        switch error as? CloudCatalogError {
        case .tokenMissing: .needsSignIn
        case .tokenExpired, .unauthorized: .tokenStale
        case .keychainDenied: .keychainDenied
        default: .failed(String(describing: error))
        }
    }
}

private extension Duration {
    var seconds: TimeInterval {
        let (whole, fraction) = components
        return TimeInterval(whole) + TimeInterval(fraction) / 1e18
    }
}
