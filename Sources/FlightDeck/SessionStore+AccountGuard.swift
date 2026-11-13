import Foundation
import IntakeKit

// The account guard's store half: noticing that an account's folder is signed in as someone
// other than the login it is pinned to (`AccountPinPolicy`), saying so once, refusing to start
// or resume a tab on it, and the five fixes. The pin rule itself is `AccountPin.swift`, the
// login bytes are `AccountCredentials.swift`, and the sheet and popover are `AccountGuardViews`.

// MARK: - Request

/// What the guard sheet is about. `Identifiable` so `RootView` can present it with
/// `.sheet(item:)`, like `AccountPickRequest`.
struct AccountGuardRequest: Identifiable, Equatable {
    enum Context: Equatable {
        /// A new tab was refused. `project` is where it would have started.
        case launchRefused(project: String?)
        /// Tabs were reopened without their agent running (a relaunch, or a reopened tab).
        case resumeRefused
        /// Opened by hand, from the Accounts pane or a tab's badge: nothing was refused just now.
        case settings
    }

    let id = UUID()
    let account: UUID
    var context: Context
}

// MARK: - Policy

enum AccountGuardPolicy {
    /// A turn just ended: the agent went from busy to anything else, or it exited. The earliest
    /// moment after a `/login` typed in a tab that anything is idle enough to look.
    static func turnEnded(old: SessionStatus?, new: SessionStatus?) -> Bool {
        guard let old else { return false }
        guard let new else { return true }
        return old.activity == .busy && new.activity != .busy
    }

    /// The one notification per mismatch occurrence.
    static func notice(for account: AgentAccount) -> (title: String, subtitle: String, body: String) {
        let expected = account.pinnedIdentity?.email ?? "the login it was set up with"
        let found = account.observedIdentity?.email ?? "someone else"
        return ("“\(account.displayName)” is signed in as someone else",
                account.agent.displayName,
                "It was set up as \(expected); its folder now holds \(found). New and resumed tabs on it are refused until you fix it. Tabs already running are untouched.")
    }

    /// `~/.claude-radify` for the login `someone@example.com` → `~/.claude-radify-someone`.
    /// Next to the original, with the prefix `AccountDirectory.discover` looks for, so a later
    /// "Scan for Accounts" finds the same folder rather than a stranger.
    static func siblingHome(of account: AgentAccount, login: String, taken: (URL) -> Bool) -> URL {
        let local = login.split(separator: "@").first.map(String.init) ?? login
        var slug = ""
        for scalar in local.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII { slug.unicodeScalars.append(scalar) }
            else if !slug.hasSuffix("-") { slug += "-" }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "login" }
        let parent = account.home.deletingLastPathComponent()
        let stem = "\(account.home.lastPathComponent)-\(slug)"
        var candidate = parent.appendingPathComponent(stem, isDirectory: true)
        var n = 2
        while taken(candidate) {
            candidate = parent.appendingPathComponent("\(stem)-\(n)", isDirectory: true)
            n += 1
        }
        return candidate
    }
}

// MARK: - Fixes, as the views see them

enum AccountGuardAction: Equatable {
    /// Put the saved login back.
    case restore
    /// Open a sign-in tab for the account's own folder.
    case signBackIn
    /// Move the tab elsewhere (`/switch-account`'s picker).
    case useAnother
    /// A refused new launch, started on this other account instead.
    case startOn(UUID)
    /// Register the login now in the folder as a new account, and put the old one back.
    case keepAsNew(name: String)
    /// Pin the account to the login now in the folder.
    case accept(name: String)
}

struct AccountGuardResult: Equatable {
    var ok: Bool
    var message: String
    /// The restored login looks unusable: the sheet puts "Sign back in" forward.
    var suggestsSignIn = false
}

enum AccountGuardAvailability: Equatable {
    case available
    case unavailable(String)

    var isAvailable: Bool { self == .available }
    var reason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// What the sheet shows, as plain values, so every state of it renders in a test.
struct AccountGuardModel: Equatable {
    var accountID: UUID
    var accountName: String
    var agentName: String
    /// The pinned login.
    var expected: String
    /// What the folder holds now.
    var found: String
    var foundOrganization: String?
    /// One line on what is and is not affected.
    var lead: String
    var restore: AccountGuardAvailability
    var keepAsNew: AccountGuardAvailability
    /// What "Sign back in" does for this agent: whether the CLI is told the address.
    var signBackInNote: String
    /// The tab that opened this, which `useAnother` moves; nil for a refused launch or the pane.
    var session: UUID?
    /// For a refused launch: the agent's other accounts a new tab can start on.
    var alternatives: [Alternative]

    struct Alternative: Equatable, Identifiable {
        var id: UUID
        var name: String
    }

    var canUseAnother: Bool { session != nil || !alternatives.isEmpty }
}

// MARK: - Store

extension SessionStore {
    // MARK: Detecting

    /// Re-reads account logins from their folders and applies them to the pins: records a
    /// mismatch (and says so, once), clears one, and keeps the saved copy of a verified login
    /// current. `ids` nil is every live account. `throttled` is the Accounts pane's timer, which
    /// asks every two seconds and must not exec the keychain tool every time. `relabel` is the
    /// pane's own business (a sign-out blanks the row's email): a launch, a resume and a finished
    /// turn read the folder for the guard alone and leave the label as it is.
    @discardableResult
    func reconcileAccountIdentities(
        _ ids: Set<UUID>? = nil, throttled: Bool = false, relabel: Bool = false
    ) -> [PreferencesStore.AccountIdentityChange] {
        guard let preferences else { return [] }
        let changes = preferences.refreshAccountIdentities(only: ids, relabelsSignedOut: relabel)
        let stamp = now()
        for change in changes {
            guard let account = preferences.account(id: change.id) else { continue }
            if change.reading.startedMismatch { notifyMismatch(account) }
            if change.reading.endedMismatch {
                notifier?.withdraw(sessionID: account.id)
                if accountGuardRequest?.account == account.id { accountGuardRequest = nil }
            }
            guard change.reading.isVerified else { continue }
            if throttled, let last = accountSnapshotChecked[account.id], stamp.timeIntervalSince(last) < 30 { continue }
            accountSnapshotChecked[account.id] = stamp
            scheduleSnapshot(of: account)
        }
        return changes
    }

    private func notifyMismatch(_ account: AgentAccount) {
        let notice = AccountGuardPolicy.notice(for: account)
        // Keyed by the account, not a tab: one banner per occurrence however many tabs run on it.
        notifier?.notify(sessionID: account.id, title: notice.title, subtitle: notice.subtitle, body: notice.body)
    }

    private func scheduleSnapshot(of account: AgentAccount) {
        guard let vault = accountVault, let login = account.pinnedIdentity?.loginKey else { return }
        let id = account.id, agent = account.agent, home = account.home
        credentialWork {
            vault.snapshotIfChanged(accountID: id, agent: agent, home: home, expectedLogin: login)
        }
    }

    /// Looks again at the accounts of every tab whose turn this tick ended.
    func reconcileAccountsOfFinishedTurns(_ transitions: [StatusTransition]) {
        guard let preferences else { return }
        var ids = Set<UUID>()
        for transition in transitions where AccountGuardPolicy.turnEnded(old: transition.old, new: transition.new) {
            guard let session = session(for: transition.id),
                  let id = preferences.resolvedAccountID(for: session.agent, in: session.accountID) else { continue }
            ids.insert(id)
        }
        if !ids.isEmpty { reconcileAccountIdentities(ids) }
    }

    // MARK: Asking

    /// This tab runs on an account whose folder is signed in as someone else.
    func accountIsMismatched(for session: Session) -> Bool {
        guard let preferences,
              let id = preferences.resolvedAccountID(for: session.agent, in: session.accountID)
        else { return false }
        return preferences.account(id: id)?.isMismatched == true
    }

    /// Every tab running on a mismatched account: the sidebar's badge. Not memoized like
    /// `accountMismatchedSessionIDs`: with no mismatched account, the common case, it is one
    /// pass over the accounts and returns.
    var loginMismatchedSessionIDs: Set<UUID> {
        guard let preferences, preferences.preferences.accounts.contains(where: \.isMismatched) else { return [] }
        return Set(repos.flatMap(\.sessions).filter(accountIsMismatched(for:)).map(\.id))
    }

    /// The mismatched account behind a tab's badge, or nil.
    func mismatchedAccount(forSession id: UUID) -> AgentAccount? {
        guard let preferences, let session = session(for: id),
              let accountID = preferences.resolvedAccountID(for: session.agent, in: session.accountID),
              let account = preferences.account(id: accountID), account.isMismatched else { return nil }
        return account
    }

    // MARK: Refusing

    /// Where a launch refusal goes. A mismatch has fixes, so it opens the sheet; every other
    /// refusal is the sentence-and-OK alert it always was.
    func reportLaunchFailure(_ error: AgentLaunchError, project: String?) {
        if case .accountMismatched(let account) = error {
            accountGuardRequest = AccountGuardRequest(account: account.id, context: .launchRefused(project: project))
            return
        }
        launchFailureReporter.report(error)
    }

    /// The sheet for tabs that were reopened without their agent. One for the first account in
    /// list order, not one per account: the badges mark the rest, and each opens its own fixes.
    func presentResumeRefusal(forAccounts ids: Set<UUID>) {
        guard accountGuardRequest == nil,
              let first = preferences?.preferences.accounts.first(where: { ids.contains($0.id) }) else { return }
        accountGuardRequest = AccountGuardRequest(account: first.id, context: .resumeRefused)
    }

    // MARK: The sheet's model

    /// What the sheet for `accountID` says and which fixes it can offer. Async because it asks
    /// the keychain whether a saved login exists, which is not done on the main thread.
    func accountGuardModel(accountID: UUID, session: UUID?, context: AccountGuardRequest.Context?) async -> AccountGuardModel? {
        guard let preferences, let account = preferences.account(id: accountID), account.isMismatched else { return nil }
        let expectedKey = account.pinnedIdentity?.loginKey
        var restore = AccountGuardAvailability.unavailable("Saved logins are not available in this build.")
        var keep = restore
        if let vault = accountVault {
            let agent = account.agent, home = account.home, id = account.id
            let probe = await onCredentialQueue { () -> (CredentialLocation, CredentialSnapshot?) in
                (vault.location(agent: agent, home: home), vault.snapshot(of: id))
            }
            if let reason = probe.0.unsupportedReason {
                restore = .unavailable(reason)
                keep = .unavailable(reason)
            } else if let saved = probe.1, saved.login == expectedKey {
                restore = .available
                keep = .available
            } else {
                let who = account.pinnedIdentity?.email ?? "the previous login"
                let why = "Flight Deck has no saved copy of \(who)'s login. It keeps one while the folder is signed in as that login, and this account has not been since it started saving."
                restore = .unavailable(why)
                keep = .unavailable(why)
            }
        }
        let alternatives: [AccountGuardModel.Alternative]
        if session == nil {
            alternatives = preferences.preferences.accounts(for: account.agent)
                .filter { $0.id != account.id && !$0.isMismatched }
                .map { .init(id: $0.id, name: $0.displayName) }
        } else {
            alternatives = []
        }
        return AccountGuardModel(
            accountID: account.id, accountName: account.displayName, agentName: account.agent.displayName,
            expected: account.pinnedIdentity?.email ?? "its original login",
            found: account.observedIdentity?.email ?? "someone else",
            foundOrganization: account.observedIdentity?.organization,
            lead: Self.guardLead(context: context, found: account.observedIdentity?.email),
            restore: restore, keepAsNew: keep,
            signBackInNote: Self.signBackInNote(agent: account.agent, expected: account.pinnedIdentity?.email),
            session: session, alternatives: alternatives)
    }

    nonisolated static func guardLead(context: AccountGuardRequest.Context?, found: String?) -> String {
        let who = found ?? "someone else"
        switch context {
        case .launchRefused?:
            return "Nothing was started: a new session on it would have run as \(who)."
        case .resumeRefused?:
            return "Its tabs were reopened but not resumed, so none of them ran as \(who)."
        case .settings?, nil:
            return "Tabs already running on it are not interrupted. New and resumed tabs on it are refused until this is fixed."
        }
    }

    /// Whether the CLI is told the address, per `AgentAdapter.loginInvocation(for:expecting:)`.
    nonisolated static func signBackInNote(agent: AgentID, expected: String?) -> String {
        let who = expected ?? "the original login"
        switch agent {
        case .claude: return "Opens a sign-in tab with \(who) filled in."
        default: return "Opens a sign-in tab. \(agent.displayName) cannot be told the address, so choose \(who) when it asks."
        }
    }

    // MARK: Fixing

    /// Runs credential work on the vault's queue and hands the answer back to the main actor.
    private func onCredentialQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            credentialWork { continuation.resume(returning: work()) }
        }
    }

    func perform(_ action: AccountGuardAction, accountID: UUID, session: UUID?, project: String?) async -> AccountGuardResult {
        switch action {
        case .restore: return await restorePreviousLogin(accountID: accountID)
        case .signBackIn: return signBackIn(accountID: accountID)
        case .useAnother:
            guard let session else { return AccountGuardResult(ok: false, message: "There is no tab to move.") }
            // The picker is a sheet of its own; two cannot be up at once, and one presented in
            // the same update that dismisses the other is dropped, so this lets the first go.
            let hadSheet = accountGuardRequest != nil
            accountGuardRequest = nil
            if hadSheet { try? await Task.sleep(for: .milliseconds(350)) }
            let answer = requestAccountPick(session)
            return AccountGuardResult(ok: answer.ok, message: answer.message)
        case .startOn(let other):
            guard let preferences, let target = preferences.account(id: other), let project else {
                return AccountGuardResult(ok: false, message: "That account is gone.")
            }
            switch await createSession(agent: target.agent, in: project, account: other) {
            case .success: return AccountGuardResult(ok: true, message: "Started on “\(target.displayName)”.")
            case .failure(let error): return AccountGuardResult(ok: false, message: error.errorDescription ?? "\(error)")
            }
        case .keepAsNew(let name): return await keepLoginAsNewAccount(accountID: accountID, name: name)
        case .accept(let name): return acceptObservedLogin(accountID: accountID, name: name)
        }
    }

    /// (a) Pin the account to the login its folder holds now, optionally renaming it. The
    /// re-read that follows takes a fresh snapshot of the new login under the new pin.
    func acceptObservedLogin(accountID: UUID, name: String) -> AccountGuardResult {
        guard let preferences, let account = preferences.account(id: accountID), let observed = account.observedIdentity
        else { return AccountGuardResult(ok: false, message: "That account is no longer mismatched.") }
        preferences.acceptObservedIdentity(id: accountID, rename: name)
        notifier?.withdraw(sessionID: accountID)
        reconcileAccountIdentities([accountID])
        let label = preferences.account(id: accountID)?.displayName ?? account.displayName
        return AccountGuardResult(ok: true, message: "“\(label)” is now \(observed.email ?? "that login"). Its projects and pools follow it.")
    }

    /// (b) A sign-in tab in the account's own folder, with the address as a hint where the CLI
    /// takes one. Polls the folder afterwards, so the badge clears when the right login lands
    /// rather than at the next turn some other tab happens to finish.
    func signBackIn(accountID: UUID) -> AccountGuardResult {
        guard let preferences, let account = preferences.account(id: accountID) else {
            return AccountGuardResult(ok: false, message: "That account is gone.")
        }
        let adapter = adapter(for: account.agent, account: account.id)
        let invocation = adapter.loginInvocation(for: account, expecting: account.pinnedIdentity?.email)
        openSignInSession(for: account, in: frontmostProjectPath ?? account.home.path, using: invocation)
        watchForLogin(of: accountID)
        return AccountGuardResult(
            ok: true,
            message: "Opened a sign-in tab for “\(account.displayName)”. \(Self.signBackInNote(agent: account.agent, expected: account.pinnedIdentity?.email))")
    }

    private func watchForLogin(of accountID: UUID) {
        accountLoginWatchers[accountID]?.cancel()
        accountLoginWatchers[accountID] = Task { @MainActor [weak self] in
            for _ in 0..<100 {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.reconcileAccountIdentities([accountID])
                if self.preferences?.account(id: accountID)?.isMismatched != true {
                    self.accountLoginWatchers[accountID] = nil
                    return
                }
            }
        }
    }

    /// The project a sign-in opens its tab in: the selected tab's, else the topmost open
    /// project's, else nil (the caller falls back to the account's own home — a first login has
    /// to start somewhere).
    var frontmostProjectPath: String? {
        if let selected = selectedSessionID,
           let repo = repos.first(where: { $0.sessions.contains { $0.id == selected } }) {
            return repo.url.path
        }
        return repos.first?.url.path
    }

    /// (d) Put the saved login back and confirm the folder reads as the pinned login again.
    func restorePreviousLogin(accountID: UUID) async -> AccountGuardResult {
        guard let vault = accountVault, let preferences, let account = preferences.account(id: accountID),
              let login = account.pinnedIdentity?.loginKey
        else { return AccountGuardResult(ok: false, message: "Saved logins are not available.") }
        let agent = account.agent, home = account.home
        let outcome = await onCredentialQueue {
            vault.restore(accountID: accountID, agent: agent, home: home, expectedLogin: login)
        }
        // Whatever happened, look again: a restore that took is what clears the mismatch.
        reconcileAccountIdentities([accountID])
        let who = account.pinnedIdentity?.email ?? "the previous login"
        switch outcome {
        case .restored:
            return AccountGuardResult(ok: true, message: "Put \(who) back in “\(account.displayName)”. Tabs already open on it keep the login they started with; restart one if it still acts as someone else.")
        case .restoredButDead(let why):
            return AccountGuardResult(ok: false, message: "Put \(who) back, but it will not work: \(why). Sign back in.", suggestsSignIn: true)
        case .unsupported(let reason):
            return AccountGuardResult(ok: false, message: reason)
        case .noSnapshot:
            return AccountGuardResult(ok: false, message: "Flight Deck has no saved copy of \(who)'s login. Sign back in instead.", suggestsSignIn: true)
        case .snapshotIsForAnotherLogin:
            return AccountGuardResult(ok: false, message: "The saved copy is of a different login than \(who). Sign back in instead.", suggestsSignIn: true)
        case .stillWrong:
            return AccountGuardResult(ok: false, message: "The saved login was written back but the folder still does not read as \(who). Sign back in instead.", suggestsSignIn: true)
        case .failed(let why):
            return AccountGuardResult(ok: false, message: "Could not put the login back: \(why)")
        }
    }

    /// (e) Register the login now in the folder as a new account, in a folder of its own, and
    /// put the previous login back where it was. Credentials and identity only: conversations
    /// and transcripts stay where they are, in the original folder.
    func keepLoginAsNewAccount(accountID: UUID, name: String) async -> AccountGuardResult {
        guard let vault = accountVault, let preferences, let account = preferences.account(id: accountID),
              let observed = account.observedIdentity, let kept = observed.loginKey,
              let pinned = account.pinnedIdentity?.loginKey
        else { return AccountGuardResult(ok: false, message: "Saved logins are not available.") }
        let destination = AccountGuardPolicy.siblingHome(of: account, login: observed.email ?? kept) { url in
            preferences.homeIsTaken(url, excluding: nil) || !AccountDirectory.isVacant(url)
        }
        let agent = account.agent, source = account.home
        let outcome = await onCredentialQueue {
            vault.keepCurrentLogin(accountID: accountID, agent: agent, source: source, destination: destination,
                                   keptLogin: kept, pinnedLogin: pinned)
        }
        switch outcome {
        case .moved(let restored):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let created = AgentAccount(
                agent: agent, displayName: trimmed.isEmpty ? (observed.email ?? destination.lastPathComponent) : trimmed,
                home: destination, cachedIdentity: observed, pinnedIdentity: observed)
            if let refusal = preferences.addAccount(created) { return AccountGuardResult(ok: false, message: refusal) }
            // Both folders read as their pins now: this clears the original's mismatch and
            // saves the new account's first snapshot.
            reconcileAccountIdentities([accountID, created.id])
            notifier?.withdraw(sessionID: accountID)
            var message = "Kept \(observed.email ?? "that login") as the new account “\(created.displayName)”, and put \(account.pinnedIdentity?.email ?? "the previous login") back in “\(account.displayName)”."
            var dead = false
            if case .restoredButDead(let why) = restored {
                dead = true
                message += " The restored login will not work (\(why)); sign “\(account.displayName)” in again."
            }
            return AccountGuardResult(ok: true, message: message, suggestsSignIn: dead)
        case .noPreviousLogin:
            return AccountGuardResult(ok: false, message: "Flight Deck has no saved copy of \(account.pinnedIdentity?.email ?? "the previous login")'s login to put back, so nothing was moved.")
        case .nothingToKeep:
            return AccountGuardResult(ok: false, message: "The folder no longer holds \(observed.email ?? "that login"), so there is nothing to keep.")
        case .unsupported(let reason):
            return AccountGuardResult(ok: false, message: reason)
        case .failed(let why):
            return AccountGuardResult(ok: false, message: "Nothing was changed: \(why).")
        }
    }
}
