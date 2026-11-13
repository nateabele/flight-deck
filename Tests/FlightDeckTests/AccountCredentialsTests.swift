import IntakeKit
import XCTest
@testable import FlightDeck

/// Where each agent keeps a login, and the saved copy of it. Every test runs on
/// `InMemoryCredentialIO` (paths that name no real directory, a keychain that is a dictionary)
/// and an in-memory snapshot store: none can read or write a real login.
final class AccountCredentialsTests: XCTestCase {
    private let io = InMemoryCredentialIO()
    private let store = InMemoryHostSecretStore()
    private let id = UUID()
    private let home = URL(fileURLWithPath: "/fake/.codex-work", isDirectory: true)
    private var auth: URL { home.appendingPathComponent("auth.json") }

    private func vault(liveness: @escaping @Sendable (AgentID, [String: Data]) -> LoginLiveness = LoginLivenessCheck.check)
        -> AccountCredentialVault {
        AccountCredentialVault(io: io, snapshots: store, liveness: liveness)
    }

    // MARK: - Locations, per agent

    /// The suffix is the first eight hex digits of sha256 of the config dir path. Checked against
    /// the real keychain on 2026-11-13: `/Users/me/.claude` is `Claude Code-credentials-b120b8a0`
    /// and `/Users/me/.claude-field-api` is `…-f5551a45`.
    func testClaudesKeychainServiceIsTheHashOfTheConfigDir() {
        XCTAssertEqual(AccountCredentialLocator.claudeService(home: URL(fileURLWithPath: "/Users/me/.claude")),
                       "Claude Code-credentials-b120b8a0")
        XCTAssertEqual(AccountCredentialLocator.claudeService(home: URL(fileURLWithPath: "/Users/me/.claude-field-api")),
                       "Claude Code-credentials-f5551a45")
    }

    func testClaudesLoginIsAKeychainItemAndTheOauthAccountKey() throws {
        let claude = URL(fileURLWithPath: "/fake/.claude-work", isDirectory: true)
        let items = try XCTUnwrap(AccountCredentialLocator.location(agent: .claude, home: claude, io: io).items)

        XCTAssertEqual(items.map(\.id), ["keychain", "file:.credentials.json", "json:.claude.json#oauthAccount"])
        XCTAssertEqual(items[0].kind, .keychain(service: AccountCredentialLocator.claudeService(home: claude), account: "tester"))
        XCTAssertEqual(items[2].kind, .jsonKey(file: claude.appendingPathComponent(".claude.json"), key: "oauthAccount"))
        XCTAssertEqual(items.map(\.role), [.secret, .secret, .identity])
    }

    func testCodexAndGrokKeepTheirLoginInAuthJson() throws {
        for agent in [AgentID.codex, .grok] {
            let items = try XCTUnwrap(AccountCredentialLocator.location(agent: agent, home: home, io: io).items)
            XCTAssertEqual(items.map(\.kind), [.file(auth)], "\(agent)")
        }
    }

    func testCodexSetToTheKeyringIsLeftAlone() {
        io.put(#"model = "gpt"\#ncli_auth_credentials_store = "keyring"  # moved"#, at: home.appendingPathComponent("config.toml"))
        let location = AccountCredentialLocator.location(agent: .codex, home: home, io: io)
        XCTAssertNil(location.items)
        XCTAssertTrue(location.unsupportedReason?.contains("keyring") == true)
    }

    func testCodexSetToFileOrNothingUsesTheFile() {
        io.put("cli_auth_credentials_store = \"file\"\n", at: home.appendingPathComponent("config.toml"))
        XCTAssertNotNil(AccountCredentialLocator.location(agent: .codex, home: home, io: io).items)
        let bare = URL(fileURLWithPath: "/fake/.codex-bare", isDirectory: true)
        XCTAssertNotNil(AccountCredentialLocator.location(agent: .codex, home: bare, io: io).items)
    }

    func testCodexAutoNeedsAFileToBeThere() {
        io.put("cli_auth_credentials_store = \"auto\"\n", at: home.appendingPathComponent("config.toml"))
        XCTAssertNil(AccountCredentialLocator.location(agent: .codex, home: home, io: io).items)
        io.put(FakeLogins.codexAuth(email: "a@x.com"), at: auth)
        XCTAssertNotNil(AccountCredentialLocator.location(agent: .codex, home: home, io: io).items)
    }

    /// Said, not guessed: neither has a place Flight Deck can put a copy.
    func testGeminiAndOpenCodeAreUnsupportedWithAReason() {
        for agent in [AgentID.gemini, .opencode] {
            let location = AccountCredentialLocator.location(agent: agent, home: home, io: io)
            XCTAssertNil(location.items, "\(agent)")
            XCTAssertFalse(location.unsupportedReason?.isEmpty ?? true, "\(agent)")
        }
        XCTAssertTrue(AccountCredentialLocator.location(agent: .gemini, home: home, io: io)
            .unsupportedReason?.contains("keychain") == true)
    }

    // MARK: - Capture

    func testCaptureReadsEveryItemThatIsThere() throws {
        let claude = URL(fileURLWithPath: "/fake/.claude-work", isDirectory: true)
        io.put(FakeLogins.claudeJSON(email: "a@x.com"), at: claude.appendingPathComponent(".claude.json"))
        try io.keychain.write(Data(FakeLogins.claudeKeychain().utf8),
                              service: AccountCredentialLocator.claudeService(home: claude), account: "tester")

        let entries = try XCTUnwrap(vault().capture(agent: .claude, home: claude))

        XCTAssertEqual(Set(entries.keys), ["keychain", "json:.claude.json#oauthAccount"],
                       "an absent plaintext fallback is not an entry")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: entries["json:.claude.json#oauthAccount"]!,
                                                              options: .fragmentsAllowed) as? [String: Any])
        XCTAssertEqual(json["emailAddress"] as? String, "a@x.com")
        XCTAssertNil(json["numStartups"], "only the one key, never the rest of the file")
    }

    func testAFailedKeychainReadCapturesNothingRatherThanAPartialLogin() throws {
        let claude = URL(fileURLWithPath: "/fake/.claude-work", isDirectory: true)
        io.put(FakeLogins.claudeJSON(email: "a@x.com"), at: claude.appendingPathComponent(".claude.json"))
        io.keychain.failsReads = true
        XCTAssertNil(vault().capture(agent: .claude, home: claude),
                     "a locked keychain is not an empty one: saving the half that was readable would overwrite a good copy")
    }

    func testAHomeWithNoSecretCapturesNothing() {
        let claude = URL(fileURLWithPath: "/fake/.claude-work", isDirectory: true)
        io.put(FakeLogins.claudeJSON(email: "a@x.com"), at: claude.appendingPathComponent(".claude.json"))
        XCTAssertNil(vault().capture(agent: .claude, home: claude), "identity alone is not a login")
    }

    // MARK: - Snapshot freshness

    private func signCodexIn(_ email: String, refresh: String = "refresh-1") {
        io.put(FakeLogins.codexAuth(email: email, refresh: refresh), at: auth)
    }

    func testAVerifiedLoginIsSavedOnceAndThenLeftAlone() throws {
        signCodexIn("a@x.com")
        let v = vault()

        XCTAssertEqual(v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"), .saved)
        XCTAssertEqual(v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"), .unchanged)
        let saved = try XCTUnwrap(v.snapshot(of: id))
        XCTAssertEqual(saved.login, "a@x.com")
        XCTAssertEqual(saved.agent, "codex")
        XCTAssertEqual(saved.entries["file:auth.json"], io.readFile(auth))
    }

    /// A token refresh or rotation changes the bytes under the same login; the copy follows.
    func testARefreshedTokenIsSavedAgain() throws {
        signCodexIn("a@x.com", refresh: "refresh-1")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")

        signCodexIn("a@x.com", refresh: "refresh-2")
        XCTAssertEqual(v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"), .saved)

        let saved = try XCTUnwrap(v.snapshot(of: id))
        XCTAssertTrue(String(data: saved.entries["file:auth.json"]!, encoding: .utf8)!.contains("refresh-2"))
    }

    /// The whole point of the guard's ordering: the good copy is the one thing that makes
    /// "put it back" possible, and a mismatched login must never replace it.
    func testAMismatchedLoginIsNeverSavedOverTheGoodCopy() throws {
        signCodexIn("a@x.com")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        let good = io.readFile(auth)

        signCodexIn("b@y.com")
        let outcome = v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")

        XCTAssertEqual(outcome, .skipped(.identityChanged))
        XCTAssertEqual(v.snapshot(of: id)?.entries["file:auth.json"], good)
        XCTAssertEqual(v.snapshot(of: id)?.login, "a@x.com")
    }

    func testAnUnsupportedAgentSavesNothing() {
        let outcome = vault().snapshotIfChanged(accountID: id, agent: .gemini, home: home, expectedLogin: "a@x.com")
        XCTAssertEqual(outcome, .skipped(.unsupported))
        XCTAssertNil(vault().snapshot(of: id))
    }

    func testASignedOutHomeSavesNothingOverTheCopy() {
        signCodexIn("a@x.com")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        try? io.removeFile(auth)
        XCTAssertEqual(v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"),
                       .skipped(.nothingToSave))
        XCTAssertEqual(v.snapshot(of: id)?.login, "a@x.com")
    }

    /// The copy lives in Flight Deck's own keychain item, never in a file: the only files this
    /// suite's IO ever holds are the agent's own login files.
    func testTheCopyIsKeptInTheSnapshotStoreNotOnDisk() {
        signCodexIn("a@x.com")
        vault().snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        XCTAssertNotNil(store.secret(for: id))
        XCTAssertEqual(AccountCredentialVault.snapshotService, "dev.flightdeck.account-login")
    }

    // MARK: - Restore

    func testRestoringPutsTheSavedLoginBackAndConfirmsTheIdentity() throws {
        signCodexIn("a@x.com", refresh: "good")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        signCodexIn("b@y.com")

        let outcome = v.restore(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")

        XCTAssertEqual(outcome, .restored)
        XCTAssertEqual(v.identity(agent: .codex, home: home)?.email, "a@x.com")
        XCTAssertTrue(io.text(at: auth)!.contains(#""refresh_token":"good""#), "the saved bytes, not a re-login")
    }

    func testRestoreWithNoSavedCopyRefuses() {
        signCodexIn("b@y.com")
        XCTAssertEqual(vault().restore(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"), .noSnapshot)
        XCTAssertEqual(currentEmail(), "b@y.com", "and nothing was touched")
    }

    private func currentEmail() -> String? { vault().identity(agent: .codex, home: home)?.email }

    func testRestoreRefusesACopyOfSomeoneElse() {
        signCodexIn("a@x.com")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        // The account was since re-pinned to b: the copy is of a different person.
        XCTAssertEqual(v.restore(accountID: id, agent: .codex, home: home, expectedLogin: "b@y.com"),
                       .snapshotIsForAnotherLogin)
    }

    func testRestoreOnAnUnsupportedAgentSaysWhy() {
        guard case .unsupported(let reason) = vault().restore(accountID: id, agent: .gemini, home: home, expectedLogin: "a@x.com")
        else { return XCTFail("expected unsupported") }
        XCTAssertTrue(reason.contains("keychain"))
    }

    /// A refresh token that is known unusable: restored, said so, and the caller falls back to a
    /// fresh sign-in.
    func testARestoredTokenKnownToBeDeadIsReportedAsDead() {
        signCodexIn("a@x.com")
        let v = vault(liveness: { _, _ in .dead("the refresh token was rotated") })
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        signCodexIn("b@y.com")

        XCTAssertEqual(v.restore(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"),
                       .restoredButDead("the refresh token was rotated"))
    }

    func testTheLocalLivenessCheckSeesWhatTheBytesCanSay() throws {
        let noRefresh = Data(FakeLogins.codexAuth(email: "a@x.com", refresh: "").utf8)
        XCTAssertEqual(LoginLivenessCheck.check(agent: .codex, entries: ["file:auth.json": noRefresh]),
                       .dead("the saved login has no refresh token"))
        let fine = Data(FakeLogins.codexAuth(email: "a@x.com").utf8)
        XCTAssertEqual(LoginLivenessCheck.check(agent: .codex, entries: ["file:auth.json": fine]), .usable)
        XCTAssertEqual(LoginLivenessCheck.check(agent: .claude,
                                                entries: ["keychain": Data(FakeLogins.claudeKeychain(refresh: "").utf8)]),
                       .dead("the saved login has no refresh token"))
        XCTAssertEqual(LoginLivenessCheck.check(agent: .grok, entries: [:]), .unknown, "nothing is claimed for grok")
    }

    func testARestoreThatDoesNotTakeIsReportedAsStillWrong() {
        signCodexIn("a@x.com")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        // A snapshot whose bytes do not read as the login it claims (corrupted, or hand-edited).
        let forged = CredentialSnapshot(agent: "codex", login: "a@x.com", takenAt: Date(),
                                        entries: ["file:auth.json": Data(FakeLogins.codexAuth(email: "b@y.com").utf8)])
        try? store.set(JSONEncoder().encode(forged), for: id)

        XCTAssertEqual(v.restore(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com"), .stillWrong)
    }

    func testAFailedWriteIsReportedNotSwallowed() {
        signCodexIn("a@x.com")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        io.failsFileWrites = true
        guard case .failed = v.restore(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        else { return XCTFail("expected failed") }
    }

    func testClaudeRestoreWritesTheKeychainItemAndOnlyTheOauthAccountKey() throws {
        let claude = URL(fileURLWithPath: "/fake/.claude-work", isDirectory: true)
        let service = AccountCredentialLocator.claudeService(home: claude)
        let json = claude.appendingPathComponent(".claude.json")
        io.put(FakeLogins.claudeJSON(email: "a@x.com"), at: json)
        try io.keychain.write(Data(FakeLogins.claudeKeychain(refresh: "old").utf8), service: service, account: "tester")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .claude, home: claude, expectedLogin: "a@x.com")

        // Somebody else logs in; claude also keeps working and bumps its own counter.
        io.put(#"{"numStartups":9,"oauthAccount":{"emailAddress":"b@y.com"}}"#, at: json)
        try io.keychain.write(Data(FakeLogins.claudeKeychain(refresh: "intruder").utf8), service: service, account: "tester")

        XCTAssertEqual(v.restore(accountID: id, agent: .claude, home: claude, expectedLogin: "a@x.com"), .restored)

        guard case .found(let secret) = io.keychain.read(service: service, account: "tester") else { return XCTFail() }
        XCTAssertTrue(String(data: secret, encoding: .utf8)!.contains("old"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: io.readFile(json)!) as? [String: Any])
        XCTAssertEqual(root["numStartups"] as? Int, 9, "the rest of .claude.json is not rolled back")
        XCTAssertEqual((root["oauthAccount"] as? [String: Any])?["emailAddress"] as? String, "a@x.com")
    }

    // MARK: - Keeping the new login

    func testKeepingTheNewLoginCopiesItIntoItsOwnHomeAndPutsTheOldOneBack() throws {
        let original = URL(fileURLWithPath: "/fake/.claude-work", isDirectory: true)
        let destination = URL(fileURLWithPath: "/fake/.claude-work-bee", isDirectory: true)
        let json = original.appendingPathComponent(".claude.json")
        let originalService = AccountCredentialLocator.claudeService(home: original)
        io.put(FakeLogins.claudeJSON(email: "a@x.com"), at: json)
        try io.keychain.write(Data(FakeLogins.claudeKeychain(refresh: "a-token").utf8), service: originalService, account: "tester")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .claude, home: original, expectedLogin: "a@x.com")
        io.put(FakeLogins.claudeJSON(email: "b@y.com"), at: json)
        try io.keychain.write(Data(FakeLogins.claudeKeychain(refresh: "b-token").utf8), service: originalService, account: "tester")

        let outcome = v.keepCurrentLogin(accountID: id, agent: .claude, source: original, destination: destination,
                                         keptLogin: "b@y.com", pinnedLogin: "a@x.com")

        XCTAssertEqual(outcome, .moved(restored: .restored))
        // The new home holds b's login, under ITS OWN keychain service.
        let newService = AccountCredentialLocator.claudeService(home: destination)
        XCTAssertNotEqual(newService, originalService)
        guard case .found(let kept) = io.keychain.read(service: newService, account: "tester") else { return XCTFail("no copy") }
        XCTAssertTrue(String(data: kept, encoding: .utf8)!.contains("b-token"))
        XCTAssertEqual(v.identity(agent: .claude, home: destination)?.email, "b@y.com")
        // The original is a again.
        guard case .found(let back) = io.keychain.read(service: originalService, account: "tester") else { return XCTFail("no original") }
        XCTAssertTrue(String(data: back, encoding: .utf8)!.contains("a-token"))
        XCTAssertEqual(v.identity(agent: .claude, home: original)?.email, "a@x.com")
        XCTAssertFalse(io.exists(destination.appendingPathComponent("projects")), "no conversation or transcript is copied")
    }

    func testKeepingWithNoSavedCopyChangesNothing() {
        let other = URL(fileURLWithPath: "/fake/.codex-new", isDirectory: true)
        signCodexIn("b@y.com")
        let outcome = vault().keepCurrentLogin(accountID: id, agent: .codex, source: home, destination: other,
                                               keptLogin: "b@y.com", pinnedLogin: "a@x.com")
        XCTAssertEqual(outcome, .noPreviousLogin)
        XCTAssertFalse(io.exists(other.appendingPathComponent("auth.json")))
        XCTAssertEqual(currentEmail(), "b@y.com")
    }

    func testKeepingUndoesItsCopyWhenTheOriginalCannotBePutBack() {
        signCodexIn("a@x.com")
        let v = vault()
        v.snapshotIfChanged(accountID: id, agent: .codex, home: home, expectedLogin: "a@x.com")
        signCodexIn("b@y.com")
        let other = URL(fileURLWithPath: "/fake/.codex-new", isDirectory: true)
        // The saved copy is unusable for a restore (it reads as someone else).
        let forged = CredentialSnapshot(agent: "codex", login: "a@x.com", takenAt: Date(),
                                        entries: ["file:auth.json": Data(FakeLogins.codexAuth(email: "c@z.com").utf8)])
        try? store.set(JSONEncoder().encode(forged), for: id)

        guard case .failed = v.keepCurrentLogin(accountID: id, agent: .codex, source: home, destination: other,
                                                keptLogin: "b@y.com", pinnedLogin: "a@x.com")
        else { return XCTFail("expected failed") }
        XCTAssertFalse(io.exists(other.appendingPathComponent("auth.json")), "no half-made account is left behind")
    }

    func testKeepingAnUnsupportedAgentRefuses() {
        guard case .unsupported = vault().keepCurrentLogin(accountID: id, agent: .gemini, source: home, destination: home,
                                                           keptLogin: "b@y.com", pinnedLogin: "a@x.com")
        else { return XCTFail("expected unsupported") }
    }
}
