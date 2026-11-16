import CryptoKit
import Foundation
import IntakeKit

// Where each agent keeps one account's login, and a copy of it Flight Deck keeps safe.
//
// The copy exists for one moment: a `/login` as somebody else inside account "Work"'s folder
// REPLACES the login there (the old tokens are gone from disk and keychain), so putting "Work"
// back is only possible if the old login was saved while it was still the right one. Hence the
// snapshot is taken while the folder's identity matches its pin, kept current as tokens refresh
// or rotate, and never taken over a mismatch.

// MARK: - Where a login lives

/// One piece of an agent's login, wherever it sits.
struct CredentialItem: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A whole file, secret to its owner (`auth.json`).
        case file(URL)
        /// One top-level key of a JSON file the agent also keeps other state in (claude's
        /// `oauthAccount` in `.claude.json`). Only that key is saved and restored: the rest of
        /// the file is project history and settings, which a restore must not roll back.
        case jsonKey(file: URL, key: String)
        case keychain(service: String, account: String)
    }

    enum Role: Equatable, Sendable {
        /// Tokens. A snapshot needs at least one.
        case secret
        /// Who the login is (the email), carried along so a restored home reads back as itself.
        case identity
    }

    /// Stable across homes, and the snapshot's key for this item: restoring into a DIFFERENT
    /// home (keep-as-new) resolves each id against that home's own locations, which for claude
    /// is a different keychain service.
    var id: String
    var kind: Kind
    var role: Role
}

/// Where an agent keeps one account's login, or why Flight Deck does not know.
enum CredentialLocation: Equatable, Sendable {
    case items([CredentialItem])
    /// The reason, in words for the UI. Never a guess: an agent whose login this build cannot
    /// place is left out of snapshot and restore, and says so.
    case unsupported(String)

    var items: [CredentialItem]? {
        if case .items(let items) = self { return items }
        return nil
    }

    var unsupportedReason: String? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }
}

/// The per-agent table. One `switch`, so a new agent's author states where its login lives or
/// states that it is unsupported — there is no default that quietly guesses.
///
/// Every row below was verified against the real CLI on the maintainer's Mac (2026-11-13):
/// - claude: the `claude` binary's own strings call `security add-generic-password -U -a <user>
///   -s <service> -X <hex>` and `security find-generic-password -a <user> -w -s <service>`, and
///   the login keychain holds `Claude Code-credentials-<8 hex>` items whose suffix is the first
///   eight hex digits of the SHA-256 of that config dir's path (checked against six real homes).
///   The unsuffixed service belongs to a `claude` with no `CLAUDE_CONFIG_DIR`, which Flight
///   Deck never launches (`AgentID.builtInHome` is a concrete directory).
/// - codex, grok: `<home>/auth.json`.
/// - gemini (`agy`): a single login-keychain item, service `gemini`, account `antigravity`,
///   shared by every Antigravity install; there is no per-account home to give it a copy of.
enum AccountCredentialLocator {
    static func location(agent: AgentID, home: URL, io: AccountCredentialIO) -> CredentialLocation {
        switch agent {
        case .claude:
            return .items([
                CredentialItem(id: "keychain", kind: .keychain(service: claudeService(home: home), account: io.userName),
                               role: .secret),
                // The plaintext fallback `claude` uses where it has no keychain. Present only
                // when it is actually there (`capture` skips an absent item), so a Mac that
                // uses the keychain never grows one.
                CredentialItem(id: "file:.credentials.json", kind: .file(home.appendingPathComponent(".credentials.json")),
                               role: .secret),
                CredentialItem(id: "json:.claude.json#oauthAccount",
                               kind: .jsonKey(file: home.appendingPathComponent(".claude.json"), key: "oauthAccount"),
                               role: .identity),
            ])
        case .codex:
            // `cli_auth_credentials_store` is codex's switch between `auth.json` and the system
            // keyring ("file" | "keyring" | "auto"). Keyring is a different mechanism with its
            // own naming, so a home set to it is left alone rather than snapshotted wrongly.
            switch codexStore(home: home, io: io) {
            case "keyring":
                return .unsupported("Codex keeps this login in the system keyring (cli_auth_credentials_store = keyring in its config.toml), not in a file Flight Deck can save.")
            case "auto" where io.readFile(home.appendingPathComponent("auth.json")) == nil:
                return .unsupported("Codex may keep this login in the system keyring (cli_auth_credentials_store = auto), and there is no auth.json here to save.")
            default:
                return .items([authFile(home)])
            }
        case .grok:
            return .items([authFile(home)])
        case .gemini:
            return .unsupported("Gemini signs in through one system keychain item shared by every Antigravity install, with no per-account home, so Flight Deck cannot save or put back a login for it.")
        case .opencode:
            return .unsupported("OpenCode keeps provider logins in files Flight Deck does not read, so it has no signed-in email to pin and no login to save.")
        }
    }

    private static func authFile(_ home: URL) -> CredentialItem {
        CredentialItem(id: "file:auth.json", kind: .file(home.appendingPathComponent("auth.json")), role: .secret)
    }

    /// `Claude Code-credentials-<first 8 hex of sha256(path)>`: the path exactly as the tab's
    /// `CLAUDE_CONFIG_DIR` carries it (`PreferencesStore.sessionEnvironment` passes `home.path`).
    static func claudeService(home: URL) -> String {
        let digest = SHA256.hash(data: Data(home.path.utf8))
        return "Claude Code-credentials-" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The value of `cli_auth_credentials_store` in `<home>/config.toml`, lowercased, or nil.
    /// A one-line scan rather than a TOML parse: it is a top-level string key, and a parser
    /// that failed on an unrelated table would lose the answer.
    static func codexStore(home: URL, io: AccountCredentialIO) -> String? {
        guard let data = io.readFile(home.appendingPathComponent("config.toml")),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("cli_auth_credentials_store"),
                  let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
            guard key == "cli_auth_credentials_store" else { continue }
            let value = trimmed[trimmed.index(after: equals)...]
            let beforeComment = value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? value
            return beforeComment.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")).lowercased()
        }
        return nil
    }
}

// MARK: - The saved copy

/// One account's saved login, as it is stored in Flight Deck's own keychain item for it.
struct CredentialSnapshot: Codable, Equatable, Sendable {
    var version = 1
    var agent: String
    /// The email (`AccountIdentity.loginKey`) the login was taken as. Restore refuses a
    /// snapshot of anybody but the account's pinned login.
    var login: String
    var takenAt: Date
    /// Item id → the bytes. For a `jsonKey` item, the key's JSON value, canonically encoded.
    var entries: [String: Data]
}

/// Whether a saved login can still be used, as far as the bytes can say.
enum LoginLiveness: Equatable, Sendable {
    case usable
    /// Known unusable, with why. Falls back to a fresh sign-in.
    case dead(String)
    /// Nothing in the bytes says either way.
    case unknown
}

enum LoginLivenessCheck {
    /// What the saved bytes alone can show. A refresh token the PROVIDER has since rotated away
    /// (a codex refresh token is single-use) looks exactly like a good one here and only shows
    /// when the agent next tries it: the restore then reads "restored" and the agent asks for
    /// a sign-in, which is why the UI keeps "Sign back in" one click away.
    static func check(agent: AgentID, entries: [String: Data]) -> LoginLiveness {
        switch agent {
        case .claude:
            let blob = entries["keychain"] ?? entries["file:.credentials.json"]
            guard let blob, let root = json(blob), let oauth = root["claudeAiOauth"] as? [String: Any] else { return .unknown }
            return (oauth["refreshToken"] as? String)?.isEmpty == false ? .usable : .dead("the saved login has no refresh token")
        case .codex:
            guard let blob = entries["file:auth.json"], let root = json(blob) else { return .unknown }
            if let key = root["OPENAI_API_KEY"] as? String, !key.isEmpty { return .usable }
            guard let tokens = root["tokens"] as? [String: Any] else { return .unknown }
            return (tokens["refresh_token"] as? String)?.isEmpty == false ? .usable : .dead("the saved login has no refresh token")
        case .grok, .gemini, .opencode:
            return .unknown
        }
    }

    private static func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

// MARK: - The vault

/// Reads an agent's login out of its home, keeps a current copy in Flight Deck's own keychain
/// items (one per account, the `HostSecretStoring` shape), and puts it back.
///
/// Not main-actor: every method does file or process work and is meant for a background queue.
/// Callers hand it plain values (the id, the agent, the home, the expected email) and it reads
/// no preferences, so it cannot be raced by an edit made while it runs.
final class AccountCredentialVault: @unchecked Sendable {
    /// Flight Deck's own keychain service for the copies. Its own, not the host secrets'
    /// `dev.flightdeck.host`, so forgetting a host can never touch an account's saved login.
    static let snapshotService = "dev.flightdeck.account-login"

    /// Where credential work runs: serial, so a snapshot queued before a login changed cannot
    /// interleave with the restore that follows it, and `.utility` because nothing waits on it
    /// but a sheet showing a spinner.
    static let queue = DispatchQueue(label: "dev.flightdeck.account-credentials", qos: .utility)

    private let io: AccountCredentialIO
    private let snapshots: HostSecretStoring
    private let liveness: @Sendable (AgentID, [String: Data]) -> LoginLiveness
    private let lock = NSLock()
    /// The digest of the bytes last saved or confirmed saved, per account, so a tick that finds
    /// nothing new costs no keychain read of our own item.
    private var seen: [UUID: Data] = [:]

    init(io: AccountCredentialIO, snapshots: HostSecretStoring,
         liveness: @escaping @Sendable (AgentID, [String: Data]) -> LoginLiveness = LoginLivenessCheck.check) {
        self.io = io
        self.snapshots = snapshots
        self.liveness = liveness
    }

    /// The production vault: real files, the `security` tool, and Flight Deck's own keychain items.
    static func system() -> AccountCredentialVault {
        AccountCredentialVault(io: SystemAccountCredentialIO(),
                               snapshots: KeychainHostSecretStore(service: snapshotService))
    }

    func location(agent: AgentID, home: URL) -> CredentialLocation {
        AccountCredentialLocator.location(agent: agent, home: home, io: io)
    }

    /// The email signed in at `home`, read through the same seam as everything else here.
    func identity(agent: AgentID, home: URL) -> AccountIdentity? {
        io.readFile(home.appendingPathComponent(agent.homeMarkerFile)).flatMap { agent.identity(fromHomeData: $0) }
    }

    // MARK: Reading a login

    /// Every item of the login at `home` that exists right now, or nil when the agent is
    /// unsupported, any item could not be READ (a failed read is not an empty one), or no secret
    /// is there at all.
    func capture(agent: AgentID, home: URL) -> [String: Data]? {
        guard let items = location(agent: agent, home: home).items else { return nil }
        var entries: [String: Data] = [:]
        for item in items {
            switch read(item) {
            case .found(let data): entries[item.id] = data
            case .missing: continue
            case .failed: return nil
            }
        }
        return items.contains { $0.role == .secret && entries[$0.id] != nil } ? entries : nil
    }

    private func read(_ item: CredentialItem) -> CredentialKeychainRead {
        switch item.kind {
        case .file(let url):
            return io.readFile(url).map(CredentialKeychainRead.found) ?? .missing
        case .keychain(let service, let account):
            return io.readKeychain(service: service, account: account)
        case .jsonKey(let file, let key):
            guard let data = io.readFile(file) else { return .missing }
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failed("unreadable JSON") }
            guard let value = root[key],
                  let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
            else { return .missing }
            return .found(bytes)
        }
    }

    private func write(_ data: Data, as item: CredentialItem) throws {
        switch item.kind {
        case .file(let url):
            try io.writeFile(data, to: url)
        case .keychain(let service, let account):
            try io.writeKeychain(data, service: service, account: account)
        case .jsonKey(let file, let key):
            var root: [String: Any] = [:]
            if let existing = io.readFile(file) {
                guard let parsed = (try? JSONSerialization.jsonObject(with: existing)) as? [String: Any] else {
                    throw AccountCredentialIOError(description: "\(file.lastPathComponent) is not JSON Flight Deck can edit")
                }
                root = parsed
            }
            root[key] = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            try io.writeFile(try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]),
                             to: file)
        }
    }

    private func remove(_ item: CredentialItem) throws {
        switch item.kind {
        case .file(let url): try io.removeFile(url)
        case .keychain(let service, let account): try io.removeKeychain(service: service, account: account)
        case .jsonKey: break
        }
    }

    // MARK: Keeping the copy current

    enum SnapshotOutcome: Equatable, Sendable {
        case saved
        /// The saved copy already holds exactly these bytes.
        case unchanged
        case skipped(Skip)
    }

    enum Skip: Equatable, Sendable {
        case unsupported
        case nothingToSave
        /// The home no longer reads as `expectedLogin`: the login changed between the identity
        /// read that said "verified" and this read of its bytes. Saving now would put somebody
        /// else's login over the good copy.
        case identityChanged
        case storeFailed
    }

    /// Saves `accountID`'s login if it is signed in as `expectedLogin` (the pin's `loginKey`)
    /// and its bytes differ from the saved copy. Called only for an account whose folder just
    /// read as its pin, and re-checks that itself, because the bytes are read AFTER that
    /// decision and a login can land in between.
    @discardableResult
    func snapshotIfChanged(accountID: UUID, agent: AgentID, home: URL, expectedLogin: String,
                           now: Date = Date()) -> SnapshotOutcome {
        guard location(agent: agent, home: home).items != nil else { return .skipped(.unsupported) }
        guard let entries = capture(agent: agent, home: home) else { return .skipped(.nothingToSave) }
        guard identity(agent: agent, home: home)?.loginKey == expectedLogin else { return .skipped(.identityChanged) }
        let digest = Self.digest(entries)
        if lock.withLock({ seen[accountID] }) == digest { return .unchanged }
        if let saved = snapshot(of: accountID), saved.login == expectedLogin, saved.entries == entries {
            lock.withLock { seen[accountID] = digest }
            return .unchanged
        }
        let snapshot = CredentialSnapshot(agent: agent.rawValue, login: expectedLogin, takenAt: now, entries: entries)
        guard let data = try? JSONEncoder().encode(snapshot) else { return .skipped(.storeFailed) }
        do { try snapshots.set(data, for: accountID) } catch { return .skipped(.storeFailed) }
        lock.withLock { seen[accountID] = digest }
        return .saved
    }

    func snapshot(of accountID: UUID) -> CredentialSnapshot? {
        snapshots.secret(for: accountID).flatMap { try? JSONDecoder().decode(CredentialSnapshot.self, from: $0) }
    }

    func forget(accountID: UUID) {
        snapshots.remove(slot: accountID)
        lock.withLock { _ = seen.removeValue(forKey: accountID) }
    }

    private static func digest(_ entries: [String: Data]) -> Data {
        var hasher = SHA256()
        for key in entries.keys.sorted() {
            hasher.update(data: Data(key.utf8))
            hasher.update(data: entries[key]!)
        }
        return Data(hasher.finalize())
    }

    // MARK: Putting a login back

    enum RestoreOutcome: Equatable, Sendable {
        /// Back, and the home reads as the pinned login again.
        case restored
        /// Back and reads right, but the saved tokens are known to be unusable: sign in again.
        case restoredButDead(String)
        case unsupported(String)
        case noSnapshot
        /// The saved copy is of somebody other than the pinned login (the pin was re-pinned
        /// since): putting it back would restore the wrong person.
        case snapshotIsForAnotherLogin
        /// Written, but the home does not read as the pinned login afterwards.
        case stillWrong
        case failed(String)
    }

    /// Writes `accountID`'s saved login back into `home` and confirms the home reads as
    /// `expectedLogin`. Everything a login consists of is replaced; nothing else in the home is
    /// touched.
    func restore(accountID: UUID, agent: AgentID, home: URL, expectedLogin: String) -> RestoreOutcome {
        let location = location(agent: agent, home: home)
        guard let items = location.items else { return .unsupported(location.unsupportedReason ?? "unsupported") }
        guard let saved = snapshot(of: accountID) else { return .noSnapshot }
        guard saved.login == expectedLogin, saved.agent == agent.rawValue else { return .snapshotIsForAnotherLogin }
        do { try apply(saved.entries, to: items) } catch { return .failed("\(error)") }
        guard identity(agent: agent, home: home)?.loginKey == expectedLogin else { return .stillWrong }
        lock.withLock { seen[accountID] = Self.digest(saved.entries) }
        if case .dead(let why) = liveness(agent, saved.entries) { return .restoredButDead(why) }
        return .restored
    }

    /// Writes `entries` to `items`. An item the login does not have is REMOVED rather than left:
    /// a leftover `.credentials.json` from the login being replaced would otherwise outrank the
    /// restored keychain item.
    private func apply(_ entries: [String: Data], to items: [CredentialItem]) throws {
        for item in items {
            if let data = entries[item.id] { try write(data, as: item) } else { try remove(item) }
        }
    }

    // MARK: Keeping the current login as its own account

    enum MoveOutcome: Equatable, Sendable {
        /// The login now in `from` is copied into `to` and `from` is back on its pinned login.
        case moved(restored: RestoreOutcome)
        case noPreviousLogin
        case unsupported(String)
        /// Nothing readable to keep: the folder holds no login, or not the one named.
        case nothingToKeep
        case failed(String)
    }

    /// Copies the login in `source` (signed in as `keptLogin`, the one the user wants to keep)
    /// into `destination`, then puts `accountID`'s saved login back into `source`. The copy is
    /// verified before the original is touched, so a failed copy leaves everything as it was.
    func keepCurrentLogin(accountID: UUID, agent: AgentID, source: URL, destination: URL,
                          keptLogin: String, pinnedLogin: String) -> MoveOutcome {
        let sourceLocation = location(agent: agent, home: source)
        guard sourceLocation.items != nil else { return .unsupported(sourceLocation.unsupportedReason ?? "unsupported") }
        // The old login must be on file BEFORE anything moves: with no copy to put back, the
        // original would be left holding the login that was just moved out of it.
        guard let saved = snapshot(of: accountID), saved.login == pinnedLogin, saved.agent == agent.rawValue
        else { return .noPreviousLogin }
        guard identity(agent: agent, home: source)?.loginKey == keptLogin,
              let current = capture(agent: agent, home: source) else { return .nothingToKeep }
        guard let target = location(agent: agent, home: destination).items else { return .unsupported("unsupported") }
        do {
            // The destination's folder is created by its first file write (`writeFile` makes
            // the parents), so a login that is keychain-only there leaves no folder behind.
            try apply(current, to: target)
        } catch {
            try? cleanUp(target)
            return .failed("\(error)")
        }
        guard identity(agent: agent, home: destination)?.loginKey == keptLogin else {
            try? cleanUp(target)
            return .failed("the copied login does not read as \(keptLogin) in its new home")
        }
        let restored = restore(accountID: accountID, agent: agent, home: source, expectedLogin: pinnedLogin)
        switch restored {
        case .restored, .restoredButDead: return .moved(restored: restored)
        default:
            // The original could not be put back; the new home is a harmless extra copy, but
            // leaving the account half-moved would mislead, so it is removed again.
            try? cleanUp(target)
            return .failed("the previous login could not be put back")
        }
    }

    private func cleanUp(_ items: [CredentialItem]) throws {
        for item in items { try remove(item) }
    }
}
