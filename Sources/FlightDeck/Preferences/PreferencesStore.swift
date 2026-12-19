import FleetKit
import Foundation
import IntakeKit
import SwiftUI

@MainActor
protocol PreferencesPersisting: AnyObject {
    func load() -> Preferences?
    func save(_ preferences: Preferences)
}

/// Preferences belong in `UserDefaults` — that is what the defaults system is for, and unlike
/// the session graph (see `FileSessionPersistence`) they are small, user-tunable, and cheap to
/// lose. The UITest gate stays hermetic by constructing `PreferencesStore` with a nil
/// persistence under `-FlightDeckResetState` (see `FlightDeckApp`), not by deleting this key.
@MainActor
final class UserDefaultsPreferencesPersistence: PreferencesPersisting {
    private let defaults: UserDefaults
    private let key = "preferences.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> Preferences? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return (try? JSONDecoder().decode(Preferences.self, from: data))?.restoringLaterAgents()
    }

    func save(_ preferences: Preferences) {
        // Written in the shape every build can read. A Debug build shares this defaults domain
        // with the installed Release, so this is the file an older build reads next — see
        // `AgentForwardCompatibility`.
        guard let data = try? JSONEncoder().encode(preferences.storedForOlderBuilds()) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Single source of truth for preferences. Owned by `FlightDeckApp` and read by both the
/// Preferences window and `SessionStore` at session-creation time.
@MainActor
final class PreferencesStore: ObservableObject {
    @Published var preferences: Preferences {
        didSet { persistence?.save(preferences) }
    }

    /// Which pane the Settings window shows. Set by whoever opens Settings — the Tools menu's
    /// "Configure Tools…" sets `.tools` before opening, which is the only way that item can
    /// keep the promise its title makes.
    ///
    /// Deliberately a sibling of `preferences` rather than a field inside it: `preferences`
    /// persists on every mutation (see the `didSet` above), so a pane stored in there would
    /// rewrite `preferences.v1` on each tab click and would reopen Settings weeks later on
    /// whatever pane was last touched. This is view state and resets every launch.
    @Published var selectedTab: PreferencesTab = .agents

    /// Which project the Projects pane has selected, when something outside the pane picked
    /// it — the project row's "Configure…" sets this alongside `selectedTab` so the pane opens
    /// on the project you right-clicked rather than on "No Project Selected".
    ///
    /// A *standardized* path, because that is what `ProjectsSettingsTab` tags its rows with; a
    /// path spelled any other way selects nothing. Transient for the same reasons `selectedTab`
    /// is, and nil whenever nobody has pointed the pane anywhere in particular.
    @Published var selectedProjectPath: String?

    /// The project whose parallel intakes the Flight Control pane is asked to open; the pane clears it. A
    /// standardized path, and transient, as `selectedProjectPath`.
    @Published var laneSettingsProject: String?
    /// Where the Tools pane should scroll to next. The pane clears it once it has, so a later
    /// visit by hand stays where the person left it.
    @Published var requestedToolsSection: ToolsPaneSection?

    private let persistence: PreferencesPersisting?

    init(persistence: PreferencesPersisting?) {
        self.persistence = persistence
        let loaded = persistence?.load()
        var migrated = loaded ?? Preferences()
        migrated.migrateAgentsIfNeeded()
        // Accounts must exist before anything resolves against them, project settings before
        // the global-flags fold has a claude row to land on either side of, so this order is
        // load-bearing, not incidental.
        migrated.migrateAccountsIfNeeded()
        // After seeding, so a first launch's freshly-minted accounts (none tombstoned yet)
        // are never the ones purged, and before anything resolves against the list. This does
        // NOT guarantee every agent keeps a live account afterward — if the user tombstoned
        // every account for one, purge drops it to zero and nothing here reseeds it; see
        // `purgeRemovedAccounts`. In this chain so it participates in the `migrated != loaded`
        // comparison below and reaches disk on the launch that performs it, rather than
        // waiting for the user's next preference edit.
        migrated.purgeRemovedAccounts()
        // After the purge, so a tombstone is never pinned, and after seeding, which is what
        // gives a first launch's accounts the cached identity this pins them to.
        migrated.migrateAccountPinsIfNeeded()
        migrated.migrateProjectSettingsIfNeeded()
        migrated.migrateGlobalFlagsIfNeeded()
        // Probes for an installed terminal, so it is done here rather than in the `tools`
        // getter: a computed property is not a place to touch `NSWorkspace`. The probe is
        // idempotent and only runs while `storedTools` is nil, and the write below settles it
        // on the launch that first runs it rather than leaving it to repeat until the user's
        // first edit.
        migrated.migrateToolsIfNeeded(terminalCommand: DefaultTerminalResolver.command())

        // Minted here rather than on first read of `installSuffix`, so that stays a pure read
        // — see its doc comment. Mutating `migrated` is also what persists it: the comparison
        // below sees a value that differs from what `load()` returned, so a freshly minted id
        // reaches disk on the same launch that minted it. That is the whole point of the
        // identifier — a suffix re-minted every launch breaks Bonjour rediscovery in exactly
        // the case it exists for, and property observers do not fire during `init`.
        if migrated.installID == nil { migrated.installID = UUID() }
        self.installSuffix = String(
            (migrated.installID ?? UUID()).uuidString.prefix(4)
        ).lowercased()

        self.preferences = migrated
        // Migration has to reach disk *here*. Assigning `preferences` inside `init` does not
        // fire the `didSet` above — Swift skips property observers on an initializing
        // assignment — so the only other write path is the user happening to edit a preference.
        // Without this the seeded accounts are re-minted with fresh `UUID()`s on every launch:
        // a `Session.accountID` stamped on launch 1 dangles on launch 2, and the tab restores
        // orphaned (no resume text, no `CLAUDE_CONFIG_DIR`, no watcher) under an "account no
        // longer exists" alert, re-persisting the dangling id so it never recovers.
        //
        // Guarded twice. A nil persistence stays hermetic — tests and `-FlightDeckResetState`
        // must not write anywhere — and a blob that migration did not actually change is not
        // rewritten, comparing against exactly what `load()` returned so a steady-state launch
        // touches no defaults key.
        if let persistence, migrated != loaded { persistence.save(migrated) }
    }

    convenience init() {
        self.init(persistence: UserDefaultsPreferencesPersistence())
    }

    // MARK: Accounts

    /// Matches `SessionStore.indexOfRepo`, which compares `standardizedFileURL.path`.
    private static func key(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    func account(id: UUID) -> AgentAccount? { preferences.accounts.first { $0.id == id } }

    /// Settings → Capacity, defaults filled. A read, so callers never write a default back by
    /// accident and rewrite `preferences.v1` on a pure lookup.
    var capacity: CapacityPreferences { preferences.capacity ?? CapacityPreferences() }

    /// One edit, one write: `preferences`' `didSet` persists once per assignment.
    func updateCapacity(_ edit: (inout CapacityPreferences) -> Void) {
        var next = capacity
        edit(&next)
        preferences.capacity = next
    }

    /// Settings → Cloud, defaults filled. A read, like `capacity`.
    var cloud: CloudPreferences { preferences.cloud ?? CloudPreferences() }

    /// One edit, one write, like `updateCapacity`.
    func updateCloud(_ edit: (inout CloudPreferences) -> Void) {
        var next = cloud
        edit(&next)
        preferences.cloud = next
    }

    /// Settings → Bookmarks, defaults filled. A read, like `capacity`.
    var bookmarks: BookmarkPreferences { preferences.bookmarks ?? BookmarkPreferences() }

    /// One edit, one write, like `updateCapacity`.
    func updateBookmarks(_ edit: (inout BookmarkPreferences) -> Void) {
        var next = bookmarks
        edit(&next)
        preferences.bookmarks = next == BookmarkPreferences() ? nil : next
    }

    /// Settings → Devices → Voice, defaults filled. A read, like `bookmarks`.
    var tower: TowerSettings { preferences.tower ?? .standard }

    /// One edit, one write, like `updateBookmarks`.
    func updateTower(_ edit: (inout TowerSettings) -> Void) {
        var next = tower
        edit(&next)
        preferences.tower = next == .standard ? nil : next
    }

    /// The pools Flight Control leases from, derived from the Accounts list (unify brief R6):
    /// `CapacityLedger`, `CapacityPoolDirectory` and `UsageService` all read this, so a pool
    /// edited in Settings → Accounts is the pool every lease sees.
    var effectivePools: [CapacityPool] { preferences.accountList.effectivePools() }

    /// One edit to the Accounts list, one write. Throws the model's refusal (and writes nothing)
    /// when an edit breaks a rule of the list — a pool of another agent's account, an unknown id.
    func updateAccountList(_ edit: (inout AccountList) throws(AccountListError) -> Void) throws(AccountListError) {
        var next = preferences.accountList
        try edit(&next)
        preferences.accountList = next
    }

    /// Removes a pool — its accounts return to top level — and every project assignment that
    /// named it, for the reason `markAccountRemoved` clears account assignments: nothing may be
    /// left pointing at a pool the user removed, or that project's tabs would launch BROKEN.
    func removePool(_ id: PoolID) throws(AccountListError) {
        try updateAccountList { list throws(AccountListError) in try list.removePool(id) }
        for (path, var settings) in preferences.projectSettings {
            let before = settings.accounts
            settings.accounts = settings.accounts.filter { $0.value != .pool(id) }
            guard settings.accounts != before else { continue }
            preferences.projectSettings[path] = settings.isEmpty ? nil : settings
        }
        if indexAccount == .pool(id) { indexAccount = nil }
        // The agent default too: a default naming a deleted pool would otherwise be ignored
        // forever by `effectiveAccountDefault` while the pane could never show who held it.
        clearAccountDefaults { $0 == .pool(id) }
    }

    // MARK: Agent defaults

    /// What `agent`'s projects run as when they have chosen none, as the user set it (nil: the
    /// topmost live account). Not validated; callers that act on it want `effectiveAccountDefault`.
    func accountDefault(for agent: AgentID) -> AccountAssignment? {
        preferences.storedAgentAccountDefaults?.assignments[agent]
    }

    /// Sets or clears (nil) `agent`'s default. Writes only on a change, like `indexAccount`.
    func setAccountDefault(_ assignment: AccountAssignment?, for agent: AgentID) {
        guard assignment != accountDefault(for: agent) else { return }
        var next = preferences.storedAgentAccountDefaults ?? AgentAccountDefaults()
        next.assignments[agent] = assignment
        preferences.storedAgentAccountDefaults = next.isEmpty ? nil : next
    }

    /// Drops every default `matches`, for the removal paths (`markAccountRemoved`, `removePool`).
    private func clearAccountDefaults(where matches: (AccountAssignment) -> Bool) {
        guard var defaults = preferences.storedAgentAccountDefaults else { return }
        defaults.assignments = defaults.assignments.filter { !matches($0.value) }
        preferences.storedAgentAccountDefaults = defaults.isEmpty ? nil : defaults
    }

    /// `agent`'s default if it still points at something that can run, else nil (the topmost
    /// account); see `AccountList.effectiveDefault`. The removal paths clear stale defaults, so
    /// the validation is defence in depth, as in `account(for:project:)`.
    func effectiveAccountDefault(for agent: AgentID) -> AccountAssignment? {
        preferences.accountList.effectiveDefault(accountDefault(for: agent), for: agent)
    }

    /// What `project` runs `agent` as: its own assignment, else the nearest ancestor folder's
    /// (`inheritedAssignment`), else the agent's default. nil is the agent's topmost live
    /// account. Every "which login" question about a project goes through here, so a project
    /// with no assignment under a pool default, or under a folder that names a pool, behaves as
    /// if it named the pool. Only the account assignment cascades; options, default agent,
    /// flywheel and drawer state stay per-path.
    func effectiveAssignment(for agent: AgentID, project: String) -> AccountAssignment? {
        projectSettings(project).accounts[agent]
            ?? inheritedAssignment(for: agent, project: project)?.assignment
            ?? effectiveAccountDefault(for: agent)
    }

    /// The assignment `agent` picks up for `project` from the nearest ancestor folder that sets
    /// one, with that folder's standardized path; nil when no ancestor sets one. Ignores the
    /// path's own setting, so the Projects pane can name what clearing an override falls back
    /// to. Ancestry is by path component (`/a/foo` is not above `/a/foobar`), and any path with
    /// a record can be an ancestor: a folder added in Settings, or a project whose worktrees
    /// live beneath it.
    func inheritedAssignment(for agent: AgentID, project: String) -> (assignment: AccountAssignment, source: String)? {
        var url = URL(fileURLWithPath: Self.key(project), isDirectory: true)
        while url.path != "/" {
            url = url.deletingLastPathComponent().standardizedFileURL
            if let assignment = preferences.projectSettings[url.path]?.accounts[agent] {
                return (assignment, url.path)
            }
        }
        return nil
    }

    /// What the capability index's refresh bills (`CapacityPreferences.indexAccount`); nil is
    /// Default. Writes only on a change: `preferences`' didSet persists every assignment, and a
    /// picker re-sets its value when the pane redraws.
    var indexAccount: AccountAssignment? {
        get { preferences.capacity?.indexAccount }
        set {
            guard newValue != indexAccount else { return }
            updateCapacity { $0.indexAccount = newValue }
        }
    }

    /// The account a new session for `agent` in `project` launches under. nil is BROKEN — an
    /// explicit assignment that no longer resolves must never silently become another login.
    ///
    /// A POOL assignment (unify brief R8) answers the pool's first live account in lease order.
    /// That is NOT what a launch runs as: launches resolve through `AccountResolver`, which
    /// leases the first member under soft from `CapacityLedger` and so needs usage this store
    /// does not have. This answer is for the callers that only need "the project's login, near
    /// enough" with no ledger at hand (the status-line settings a new claude tab inherits). A
    /// pool with no live account, or one that no longer exists, is BROKEN (nil) for the same
    /// reason a missing account is.
    func account(for agent: AgentID, project: String) -> AgentAccount? {
        switch effectiveAssignment(for: agent, project: project) {
        case .account(let assigned)?:
            // A tombstone here is answered as nil — i.e. BROKEN — rather than by silently
            // falling through to the topmost account, which is the wrong-login bug this
            // method's nil exists to prevent. `markAccountRemoved` clears these assignments,
            // so this is defence in depth rather than a reachable state.
            return account(id: assigned).flatMap { $0.isRemoved ? nil : $0 }
        case .pool(let pool)?:
            guard let first = effectivePools.first(where: { $0.id == pool && $0.agent == agent })?.accounts.first else { return nil }
            return account(id: first)
        case nil:
            return preferences.accounts.first { $0.agent == agent && !$0.isRemoved }
        }
    }

    /// Normalises a stored `Session.accountID`. nil means the agent's built-in home — not "the
    /// current default" — so a legacy tab and a tab created today on that home share one
    /// identity, and one home can never carry two instance keys.
    ///
    /// BOTH branches are unfiltered on purpose: every caller passes an existing tab's
    /// `Session.accountID`, so this is identity resolution and never a default. Choosing an
    /// account for something *new* goes through `account(for:project:)`, which does filter.
    func resolvedAccountID(for agent: AgentID, in stored: UUID?) -> UUID? {
        // A tombstoned account MUST still resolve here, or a live tab running as it re-keys
        // mid-run. See `AgentAccount.removedAt`.
        if let stored { return account(id: stored)?.id }
        // The nil branch skipped tombstones for a while, on the theory that it is a default.
        // It is not: nil is what every tab persisted before accounts existed carries, so this
        // is those tabs' identity. Filtering here left them unprotected by the very tombstone
        // that protects a stored id — tombstone the built-in account with a legacy tab open
        // and this answered nil, flipping that running tab's `instance(for:)` key from
        // `builtIn.id` to nil while `home(ofAccount: nil, agent:)` names the same directory
        // the tombstone does. One home under two keys is exactly the failure the tombstone
        // exists to remove: a second `SessionStatusWatcher` on `~/.claude/sessions`, a second
        // `codex app-server` on one `session_index.jsonl`, and `stopStatusWatchingIfUnused`
        // unable to reach the old entries to tear them down for the rest of the run.
        // (Removing the built-in account became possible when `AccountsSection.canRemove`
        // dropped its `isBuiltIn` refusal.) After the launch purge no tombstoned built-in
        // account survives, so this answers nil again for anyone who really has none.
        return preferences.accounts.first { $0.agent == agent && $0.isBuiltIn }?.id
    }

    /// Global agent options merged with the project's. Applies whenever that agent launches
    /// here, independently of `defaultAgent` — the Projects dropdown chooses what you edit and
    /// what ⌘N picks, not whether an override is in force.
    func resolvedOptions(for agent: AgentID, project: String) -> AgentOptions {
        let global = preferences.agents.first { $0.id == agent }?.options
        let override = preferences.projectSettings[Self.key(project)]?.options[agent]
        switch (global ?? AgentOptions.empty(for: agent), override) {
        case (.claude(let g), .claude(let p)?): return .claude(FlagSetMerge.merge(global: g, project: p))
        case (.codex(let g), .codex(let p)?):   return .codex(CodexThreadOptions.merge(global: g, project: p))
        case (.grok(let g), .grok(let p)?):     return .grok(GrokOptions.merge(global: g, project: p))
        case (.gemini(let g), .gemini(let p)?): return .gemini(GeminiOptions.merge(global: g, project: p))
        case (.opencode(let g), .opencode(let p)?): return .opencode(OpenCodeOptions.merge(global: g, project: p))
        case (let g, _):                        return g
        }
    }

    /// The agent list as this project sees it: its default agent promoted to the front, every
    /// other agent following in global order. Feeds `NewSessionAffordance`, so ⌘N is always the
    /// project's agent and no agent is left unreachable by shortcut.
    func agentOrder(forProject project: String) -> [AgentSettings] {
        let global = preferences.agents
        guard let preferred = preferences.projectSettings[Self.key(project)]?.defaultAgent,
              let row = global.first(where: { $0.id == preferred })
        else { return global }
        return [row] + global.filter { $0.id != preferred }
    }

    /// The account each of `agents` currently resolves to for `project` — what
    /// `NewSessionAffordance.menu`'s checkmark compares against, so a click in the dropdown
    /// and a bare ⌘N can never disagree about which login either one would use. An agent this
    /// project has no account for at all is simply absent from the map, not mapped to nil.
    func resolvedAccounts(for agents: [AgentSettings], project: String) -> [AgentID: UUID] {
        Dictionary(uniqueKeysWithValues: agents.compactMap { settings in
            account(for: settings.id, project: project).map { (settings.id, $0.id) }
        })
    }

    /// The label of the pool each of `agents` bills to in `project`, for the agents whose
    /// effective assignment is a live pool. `NewSessionAffordance.menu` puts a pool row on
    /// these: their ⌘N must launch through the pool's lease, not as `resolvedAccounts`' answer
    /// (the pool's first member, whatever its usage).
    func assignedPoolLabels(for agents: [AgentSettings], project: String) -> [AgentID: String] {
        agents.reduce(into: [AgentID: String]()) { result, settings in
            guard case .pool(let id)? = effectiveAssignment(for: settings.id, project: project),
                  let pool = effectivePools.first(where: { $0.id == id && $0.agent == settings.id })
            else { return }
            result[settings.id] = pool.label
        }
    }

    /// Whether any account — tombstoned included — already occupies this home.
    ///
    /// Tombstones were filtered here for a while, so that "recover from an accidental removal"
    /// could re-add the same directory immediately. That is the collision this check exists to
    /// refuse: the tombstone still keys the removed account's *live tabs* at the old id, while
    /// the re-added record gets a fresh one, so one home ends up under two ids and the first
    /// new tab on the new record puts a second `CodexStack` on that home's
    /// `session_index.jsonl`. The launch purge releases the home instead, which is what
    /// `AccountDraft.Validation.homeAlreadyUsed`'s message tells the user.
    func homeIsTaken(_ home: URL, excluding id: UUID?) -> Bool {
        preferences.accounts.contains {
            $0.id != id && AgentAccount.key($0.home) == AgentAccount.key(home)
        }
    }

    /// Adds an account at the top level of the Accounts list, or returns why it cannot be added
    /// (gemini has only its built-in account — `AccountList.addRefusal(for:)`) and adds nothing.
    @discardableResult
    func addAccount(_ account: AgentAccount) -> String? {
        // Added already signed in: it is registered as that login. One added before its first
        // sign-in has nothing to pin and takes its pin from its first identity read.
        var account = account
        if account.pinnedIdentity?.loginKey == nil, account.cachedIdentity?.loginKey != nil {
            account.pinnedIdentity = account.cachedIdentity
        }
        do throws(AccountListError) {
            try updateAccountList { list throws(AccountListError) in try list.add(account) }
            return nil
        } catch {
            if case .addRefused(let reason) = error { return reason }
            return "\(error)"
        }
    }

    func renameAccount(id: UUID, to name: String) {
        guard let index = preferences.accounts.firstIndex(where: { $0.id == id }) else { return }
        preferences.accounts[index].displayName = name
    }

    func relocateAccount(id: UUID, to home: URL) {
        guard let index = preferences.accounts.firstIndex(where: { $0.id == id }) else { return }
        preferences.accounts[index].home = home
        // A different folder is a different login by the user's own hand, so this RE-pins
        // rather than reading the new folder against the old pin and calling it a mismatch.
        let identity = AccountDirectory.identity(atHome: home, agent: preferences.accounts[index].agent)
        preferences.accounts[index].cachedIdentity = identity
        preferences.accounts[index].pinnedIdentity = identity
        preferences.accounts[index].observedIdentity = nil
    }

    /// One account's identity as `refreshAccountIdentities` read it.
    struct AccountIdentityChange: Equatable {
        var id: UUID
        var reading: AccountPinPolicy.Reading
    }

    /// Re-reads live accounts' identities from their homes and applies each to its pin
    /// (`AccountPinPolicy`): a login that is not the pinned one is RECORDED as a mismatch
    /// rather than written over the label. Returns one change per account examined, so the
    /// caller can notify on a new mismatch and snapshot the credentials of a verified one.
    ///
    /// A login is done by the agent itself, in a tab, and nothing tells Flight Deck when it
    /// finishes, so this runs on the Accounts pane's timer, before a tab launches or resumes
    /// on an account, and when a tab ends a turn. `only` narrows it to those accounts (the
    /// launch and turn-end callers know which one they care about); nil is every live one.
    ///
    /// Writes only what changed: every preferences write is persisted, and `readAt` is ignored
    /// by the comparison, so an unchanged login does not save the blob every tick.
    @discardableResult
    func refreshAccountIdentities(only ids: Set<UUID>? = nil, relabelsSignedOut: Bool = true) -> [AccountIdentityChange] {
        var accounts = preferences.accounts
        var changes: [AccountIdentityChange] = []
        var dirty = false
        for index in accounts.indices where !accounts[index].isRemoved && ids?.contains(accounts[index].id) != false {
            let read = AccountDirectory.identity(atHome: accounts[index].home, agent: accounts[index].agent)
            let reading = AccountPinPolicy.apply(read, to: &accounts[index], relabelsWhenSignedOut: relabelsSignedOut)
            dirty = dirty || reading.changed
            changes.append(AccountIdentityChange(id: accounts[index].id, reading: reading))
        }
        if dirty { preferences.accounts = accounts }
        return changes
    }

    /// Re-pins `id` to the login its folder holds now, optionally renaming it. The "accept" fix.
    func acceptObservedIdentity(id: UUID, rename name: String? = nil) {
        guard let index = preferences.accounts.firstIndex(where: { $0.id == id }),
              preferences.accounts[index].isMismatched else { return }
        AccountPinPolicy.acceptObserved(&preferences.accounts[index])
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { preferences.accounts[index].displayName = trimmed }
    }

    /// Tombstones the account AND drops every project assignment naming it, so nothing is left
    /// pointing at a login the user removed. A record emptied by that clearing is removed,
    /// matching how an emptied flag override already drops a project from the list.
    ///
    /// Stamps rather than deletes: see `AgentAccount.removedAt` for the running-tab identity
    /// this protects.
    func markAccountRemoved(id: UUID) {
        guard let index = preferences.accounts.firstIndex(where: { $0.id == id }) else { return }
        preferences.accounts[index].removedAt = Date()
        for (path, var settings) in preferences.projectSettings {
            let before = settings.accounts
            settings.accounts = settings.accounts.filter { $0.value != .account(id) }
            guard settings.accounts != before else { continue }
            preferences.projectSettings[path] = settings.isEmpty ? nil : settings
        }
        // Back to Default for the reason project assignments are cleared: an index that names a
        // removed account would refuse every weekly refresh until someone opened its pane.
        if indexAccount == .account(id) { indexAccount = nil }
        clearAccountDefaults { $0 == .account(id) }
    }

    func projectSettings(_ path: String) -> ProjectSettings {
        preferences.projectSettings[Self.key(path)] ?? ProjectSettings()
    }

    /// The single write path, so an emptied record can never linger with its badge hidden and
    /// its Remove button disabled.
    func setProjectSettings(_ path: String, _ settings: ProjectSettings) {
        preferences.projectSettings[Self.key(path)] = settings.isEmpty ? nil : settings
    }

    /// Sorted so the Projects tab's list order is stable across launches.
    var configuredProjectPaths: [String] { preferences.projectSettings.keys.sorted() }

    // MARK: Shell

    func resolvedShell(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        ShellResolver.resolve(environment: environment, override: preferences.shell.shellOverride)
    }

    /// The environment overrides handed to `Ghostty.SurfaceConfiguration`. Only the deltas
    /// are returned; libghostty merges them over the inherited environment.
    ///
    /// The marker is blanked rather than removed because the surface config can only *set*
    /// variables, not unset them — and `claude` treats an empty value as absent.
    ///
    /// `account` is what actually binds the tab's shell to a login, and it is applied **last**
    /// — over anything typed into the Shell pane. A user who typed `CLAUDE_CONFIG_DIR` there
    /// must not be able to silently repoint a tab at another home: every watcher, every
    /// registry key and every resumed conversation is derived from the account the tab was
    /// stamped with, so a hand-typed variable that disagreed would produce a tab observed in
    /// one home and running in another. nil means no account to bind to — a store with none
    /// configured — and leaves the environment exactly as it was before accounts existed.
    ///
    /// The pair is built here rather than through `AgentAdapter.environment(for:)` on purpose:
    /// preferences must not depend on the adapter layer, and `AgentID` already owns the
    /// variable's name, so this is the same expression that default evaluates.
    ///
    /// `flywheel`, if present, is applied last, after everything above — a session running
    /// under a flywheel identity must see its own `AGENT_NAME` regardless of
    /// what the account or shell prefs set.
    ///
    /// **This is not the whole launch environment, and nothing agent-specific belongs here.**
    /// What an *agent* needs of its host — claude's `FLIGHT_DECK_EVENT_DIR`, say — comes from
    /// `AgentAdapter.launchEnvironment` and is merged over this by
    /// `SessionStore.launchEnvironment(for:adapter:orphaned:)`, which is the one place the two
    /// meet. Adding such a variable here instead would put a second, adapter-blind expression
    /// of it in the codebase: exactly the duplication that left the hook feed switched off in
    /// production while both halves' unit tests passed.
    func sessionEnvironment(
        for account: AgentAccount? = nil,
        flywheel: FlywheelIdentity? = nil,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = preferences.shell.environment
        // Blanked rather than removed: this dictionary is an overlay on the shell's inherited
        // environment, so absence would let the inherited marker through. Only the marker, not
        // `ClaudeProfile.childSessionVariables` whole — the user's toggle has always named
        // exactly this one variable.
        if preferences.shell.clearChildSessionMarker,
           inherited[ClaudeProfile.childSessionMarker] != nil {
            environment[ClaudeProfile.childSessionMarker] = ""
        }
        if let account, let key = account.agent.homeEnvironmentKey {
            environment[key] = account.home.path
        }
        environment["FD_OUTLOG_BUDGET"] = String(scrollbackBudgetBytes)
        if let flywheel {
            environment.merge(flywheel.environment) { _, new in new }
        }
        return environment
    }

    /// Bytes `fd-abduco` keeps in its replay ring for every session's shell, regardless of
    /// agent. Reads through the optional so an unconfigured `Preferences` (or one predating
    /// this field) defaults to 4 MiB — see `ShellPreferences.scrollbackBudgetBytes`. Clamped
    /// on write to `[256 KiB, 16 MiB]`: the daemon sizes a fixed ring from this value at
    /// cold-create, so a value handed to it must stay within limits that are neither a
    /// pointless sliver nor an unbounded per-session allocation.
    var scrollbackBudgetBytes: Int {
        get { preferences.shell.scrollbackBudgetBytes ?? (4 * 1024 * 1024) }
        set {
            var shell = preferences.shell
            shell.scrollbackBudgetBytes = min(max(newValue, 262_144), 16_777_216)
            preferences.shell = shell
        }
    }

    /// Whether idle sessions are put to sleep automatically. Reads through the optional so an
    /// unconfigured `Preferences` (or one predating this field) keeps today's behaviour — see
    /// `ShellPreferences.idleSleepEnabled`.
    var idleSleepEnabled: Bool {
        get { preferences.shell.idleSleepEnabled ?? true }
        set {
            var shell = preferences.shell
            shell.idleSleepEnabled = newValue
            preferences.shell = shell
        }
    }

    /// Seconds an idle session waits before it is put to sleep. Reads through the optional the
    /// same way `idleSleepEnabled` does — see `ShellPreferences.sleepIdleThresholdSeconds`.
    var sleepIdleThresholdSeconds: Int {
        get { preferences.shell.sleepIdleThresholdSeconds ?? 600 }
        set {
            var shell = preferences.shell
            shell.sleepIdleThresholdSeconds = newValue
            preferences.shell = shell
        }
    }

    /// Whether transient API failures are retried automatically. Defaults OFF — unlike the
    /// other shell toggles, this one acts on the user's behalf by typing.
    var autoRetriesAPIErrors: Bool {
        get { preferences.shell.autoRetryAPIErrors ?? false }
        set {
            var shell = preferences.shell
            shell.autoRetryAPIErrors = newValue
            preferences.shell = shell
        }
    }

    // MARK: Confirmations

    /// Whether closing a project with several sessions asks first. Phrased positively — the
    /// stored flag is a suppression, but every reader wants the question, and a checkbox
    /// labelled with a negative is a checkbox people get backwards.
    var confirmsProjectClose: Bool {
        get { !(preferences.confirmations?.suppressProjectClose ?? false) }
        set {
            var confirmations = preferences.confirmations ?? ConfirmationPreferences()
            confirmations.suppressProjectClose = !newValue
            preferences.confirmations = confirmations
        }
    }

    // MARK: Claude

    /// Whether sessions recorded as working at shutdown are prompted to continue on the
    /// next launch. Reads through the optional so an unconfigured `Preferences` is off.
    var autoResumesRunningSessions: Bool {
        get { preferences.claude?.autoResumeRunningSessions ?? false }
        set {
            var claude = preferences.claude ?? ClaudePreferences()
            claude.autoResumeRunningSessions = newValue
            preferences.claude = claude
        }
    }

    /// Whether a paired phone may send Escape at a dialog this Mac cannot name.
    ///
    /// Default off. The action itself is the same Escape the Deny button already sends, but
    /// it is sent *blind* — with no call id, because there is none — so it is opt-in until
    /// the deferred-flush case it exists for is understood.
    var allowsBlockedPromptAbort: Bool {
        get { preferences.claude?.allowsBlockedPromptAbort ?? false }
        set {
            var claude = preferences.claude ?? ClaudePreferences()
            claude.allowsBlockedPromptAbort = newValue
            preferences.claude = claude
        }
    }

    // MARK: Guided mode

    /// The global answer to "Do you write code?"; never answered reads as developer.
    var guideMode: GuideMode {
        get { preferences.guide?.mode ?? .developer }
        set {
            var guide = preferences.guide ?? GuidePreferences()
            guide.mode = newValue
            preferences.guide = guide
        }
    }

    /// Whether the first-run question has been answered. A mode chosen in Settings answers it too.
    var firstRunAnswered: Bool {
        get { preferences.guide?.firstRunAnswered == true || preferences.guide?.mode != nil }
        set {
            var guide = preferences.guide ?? GuidePreferences()
            guide.firstRunAnswered = newValue
            preferences.guide = guide
        }
    }

    /// Whether the question was put to the person and never answered. Only a stored false says so:
    /// nothing stored is a user from before the question, who is not asked.
    var firstRunPending: Bool { preferences.guide?.firstRunAnswered == false && !firstRunAnswered }

    /// A project's own choice wins over the global mode, in either direction.
    func isGuided(project: String) -> Bool { Self.isGuided(project: project, in: preferences) }

    /// Takes the preferences so a change can be compared with what it replaces.
    static func isGuided(project: String, in preferences: Preferences) -> Bool {
        preferences.projectSettings[key(project)]?.guided ?? ((preferences.guide?.mode ?? .developer) != .developer)
    }

    /// The "A little" answer asks for more explanation, but only in a project that is guided.
    func explainsMore(project: String) -> Bool {
        isGuided(project: project) && guideMode == .guidedExplain
    }

    // MARK: Tools

    /// The configured tools, in overlay order. The single accessor the menu, the overlay and
    /// the preferences pane all read and write through.
    var tools: [ToolDefinition] {
        get { preferences.tools }
        set { preferences.tools = newValue }
    }

    // MARK: Paired devices

    var pairedDevices: [PairedDevice] { preferences.pairedDevices ?? [] }

    /// Four hex characters disambiguating this Mac's advertised Bonjour name, so a phone that
    /// remembers which Mac it paired with keeps resolving it after a relaunch. A suffix
    /// regenerated per launch would break rediscovery in exactly the case it exists for.
    ///
    /// Computed once in `init` rather than minted on first read. It is displayed in the
    /// pairing UI, and a getter that minted-and-persisted would mutate `@Published` state
    /// during a SwiftUI `body` evaluation — the "Modifying state during view update" hazard.
    /// Making it a stored `let` means the read is pure by construction rather than by
    /// convention about who is allowed to call it.
    let installSuffix: String

    /// What `FleetService` starts its listener with. A revoked device is absent here, which
    /// is the entirety of what revocation means — and an expired provisional one is filtered
    /// here too, so an unclaimed pairing window stops being a key the instant anything asks
    /// for the accepted set, rather than only once whoever is watching the clock remembers to
    /// prune it. `at` defaults to `Date()` and is a parameter only so a test can pin "after
    /// the window closed" without a real sleep.
    func deviceKeys(at now: Date = Date()) -> [FleetDeviceKey] {
        pairedDevices.filter { $0.isLive(at: now) }.map { $0.key() }
    }

    func upsert(_ device: PairedDevice) {
        var devices = pairedDevices
        if let at = devices.firstIndex(where: { $0.slot == device.slot }) {
            devices[at] = device
        } else {
            devices.append(device)
        }
        preferences.pairedDevices = devices
    }

    func revokeDevice(slot: UUID) {
        preferences.pairedDevices = pairedDevices.filter { $0.slot != slot }
    }

    /// The user naming a device on this Mac. Sticky: it marks the device user-named, so the
    /// name the phone claims in every `hello` stops overwriting it — see `adoptClaimedName`.
    func renameDevice(slot: UUID, to name: String) {
        mutateDevice(slot) {
            $0.name = name
            $0.storedUserNamed = true
        }
    }

    /// The device saying what it calls itself. Adopted on every attach, so renaming the
    /// phone shows up here too — but never over a name the user typed, which is the whole
    /// point of `PairedDevice.isUserNamed`.
    func adoptClaimedName(slot: UUID, _ name: String) {
        mutateDevice(slot) {
            guard !$0.isUserNamed else { return }
            $0.name = name
        }
    }

    func noteDeviceSeen(slot: UUID, at date: Date) {
        mutateDevice(slot) { $0.lastSeenAt = date }
    }

    private func mutateDevice(_ slot: UUID, _ body: (inout PairedDevice) -> Void) {
        var devices = pairedDevices
        guard let at = devices.firstIndex(where: { $0.slot == slot }) else { return }
        body(&devices[at])
        preferences.pairedDevices = devices
    }

    // MARK: Fleet listener

    /// The port to ask for at launch — what the listener bound to last time, or nil if it has
    /// never bound. See `Preferences.fleetPort` for why a paired phone depends on this.
    var fleetPort: UInt16? { preferences.fleetPort }

    /// Records the port the listener actually bound to, including one the OS chose after the
    /// remembered port turned out to be taken — the fallback has to be remembered too, or the
    /// next launch keeps asking for a port that is not coming back.
    ///
    /// Guarded on a real change so the steady state touches no defaults key: `reloadKeys()`
    /// runs on every arm, expiry and revocation, and each of those rebinds the same port and
    /// lands here. Unlike `installID` this is minted well after `init`, from
    /// `FleetService.start`, so the `didSet` on `preferences` does fire and no explicit
    /// `persistence.save` is needed to get it to disk.
    func rememberFleetPort(_ port: UInt16) {
        guard preferences.fleetPort != port else { return }
        preferences.fleetPort = port
    }
}
