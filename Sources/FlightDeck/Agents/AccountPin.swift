import Foundation

/// What a re-read of an account's home means for the login that account is pinned to.
///
/// Pure, so the rule is testable without a disk: `PreferencesStore.refreshAccountIdentities`
/// reads the home and hands the answer here, and the same call is made from the Accounts pane's
/// timer, before a tab launches or resumes on the account, and when a tab on it ends a turn.
///
/// The rule exists because identity used to be a label that followed the folder. A `/login` as
/// somebody else inside account "Work"'s folder rewrote the label silently, and "Work" went on
/// running as another person — its projects, pools and usage following along without a word.
enum AccountPinPolicy {
    enum State: Equatable {
        /// Nobody is signed in, or the home names no email. NOT a mismatch: there is no wrong
        /// login in a folder with no login, and a sign-out must not lock the account.
        case signedOut
        /// The account had no pin and the read supplied one (an account added before its
        /// first sign-in).
        case pinned
        case matchesPin
        /// The folder holds a login whose email is not the pinned one.
        case mismatch
    }

    struct Reading: Equatable {
        var state: State
        /// The account record changed (and so must be written back). False for an unchanged
        /// read, which must not rewrite `preferences.v1` on every tick.
        var changed: Bool
        /// A mismatch occurrence began with this read: the account was not mismatched before,
        /// or the login in the folder is a different one than the last read saw. The one
        /// moment a user notification is sent — never once per tick of an unchanged mismatch.
        var startedMismatch: Bool
        /// The account WAS mismatched and no longer is (the right login came back, or the
        /// folder was signed out).
        var endedMismatch: Bool
        /// The login in the folder is the pinned one, right now. What a credential snapshot
        /// may be taken under, and nothing else.
        var isVerified: Bool { state == .matchesPin || state == .pinned }
    }

    /// Applies one read of `account`'s home to it. `read` is nil for a signed-out or unreadable
    /// home, and for an agent that has no identity reader at all (gemini, opencode): those are
    /// never pinned and never mismatched.
    ///
    /// `relabelsWhenSignedOut` is whether a sign-out also blanks the label (`cachedIdentity`),
    /// as the Accounts pane always has. It is true only for the pane's timer and its Refresh
    /// Identity item: a launch, a resume and a finished turn look at the folder for the guard's
    /// sake alone, and must not rewrite what the row says because a file was briefly unreadable.
    @discardableResult
    static func apply(_ read: AccountIdentity?, to account: inout AgentAccount,
                      relabelsWhenSignedOut: Bool = true) -> Reading {
        let before = account
        let state: State
        if let key = read?.loginKey {
            if account.pinnedIdentity?.loginKey == nil {
                account.pinnedIdentity = read
                account.cachedIdentity = read
                account.observedIdentity = nil
                state = .pinned
            } else if account.pinnedIdentity?.loginKey == key {
                account.cachedIdentity = read
                account.observedIdentity = nil
                state = .matchesPin
            } else {
                // The label stays on the login that matched: see `AgentAccount.observedIdentity`.
                account.observedIdentity = read
                state = .mismatch
            }
        } else {
            // Today's behaviour for the label: it goes blank when the login does.
            if relabelsWhenSignedOut { account.cachedIdentity = read }
            account.observedIdentity = nil
            state = .signedOut
        }
        return finish(state, before: before, account: &account)
    }

    private static func finish(_ state: State, before: AgentAccount, account: inout AgentAccount) -> Reading {
        let changed = !AccountIdentity.sameContent(account.cachedIdentity, before.cachedIdentity)
            || !AccountIdentity.sameContent(account.pinnedIdentity, before.pinnedIdentity)
            || !AccountIdentity.sameContent(account.observedIdentity, before.observedIdentity)
        // An unchanged read keeps the old `readAt`s, so the record compares equal to what is
        // stored and nothing is persisted.
        if !changed { account = before }
        let startedMismatch = state == .mismatch
            && account.observedIdentity?.loginKey != before.observedIdentity?.loginKey
        return Reading(state: state, changed: changed, startedMismatch: startedMismatch,
                       endedMismatch: before.isMismatched && !account.isMismatched)
    }

    /// Re-pins `account` to whoever is in its folder now: the fix for "that is me, keep it".
    /// A no-op for an account with nothing observed.
    static func acceptObserved(_ account: inout AgentAccount) {
        guard let observed = account.observedIdentity else { return }
        account.pinnedIdentity = observed
        account.cachedIdentity = observed
        account.observedIdentity = nil
    }
}

extension Preferences {
    /// Pins every account that has a cached login to it, once. An existing account is, by
    /// definition, registered as whoever it showed when this build first saw it: that is the
    /// best answer there is, and leaving the pin nil would make the first read after launch pin
    /// whoever happens to be in the folder THEN — which is the very login this guards against.
    ///
    /// In `PreferencesStore.init`'s migration chain, so it reaches disk on the launch that
    /// performs it. Guarded like `purgeRemovedAccounts` and for the same reason: writing
    /// `accounts` sets `storedAccountList`, which would defeat the seed-once check in
    /// `migrateAccountsIfNeeded` for a blob that never had one.
    mutating func migrateAccountPinsIfNeeded() {
        guard storedAccountList != nil || storedAccounts != nil else { return }
        var accounts = self.accounts
        var changed = false
        for index in accounts.indices where accounts[index].pinnedIdentity?.loginKey == nil {
            guard let cached = accounts[index].cachedIdentity, cached.loginKey != nil else { continue }
            accounts[index].pinnedIdentity = cached
            changed = true
        }
        if changed { self.accounts = accounts }
    }
}
