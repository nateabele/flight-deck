import IntakeKit
import XCTest
@testable import FlightDeck

/// The pin: the login an account is held to, and what a re-read of its folder means for it.
/// Before it, a `/login` as somebody else rewrote the label and the account went on running as
/// another person under the old name.
@MainActor
final class AccountPinTests: XCTestCase {
    private func identity(_ email: String?, org: String? = nil, at seconds: TimeInterval = 0) -> AccountIdentity {
        AccountIdentity(email: email, organization: org, readAt: Date(timeIntervalSince1970: seconds))
    }

    private func account(pinned: String? = nil, cached: String? = nil) -> AgentAccount {
        AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/tmp/w"),
                     cachedIdentity: cached.map { identity($0) }, pinnedIdentity: pinned.map { identity($0) })
    }

    // MARK: - The rule

    func testTheFirstReadOfAnUnpinnedAccountPinsIt() {
        var a = account()
        let reading = AccountPinPolicy.apply(identity("a@x.com", org: "X"), to: &a)

        XCTAssertEqual(reading.state, .pinned)
        XCTAssertEqual(a.pinnedIdentity?.email, "a@x.com")
        XCTAssertEqual(a.cachedIdentity?.email, "a@x.com")
        XCTAssertFalse(a.isMismatched)
        XCTAssertTrue(reading.isVerified, "a login that has just become the pin is the pin")
    }

    func testAMatchingReadRefreshesTheLabelAndKeepsThePin() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        let reading = AccountPinPolicy.apply(identity("a@x.com", org: "New Org", at: 5), to: &a)

        XCTAssertEqual(reading.state, .matchesPin)
        XCTAssertTrue(reading.changed)
        XCTAssertEqual(a.cachedIdentity?.organization, "New Org")
        XCTAssertNil(a.pinnedIdentity?.organization, "an org rename is not a re-pin")
        XCTAssertFalse(a.isMismatched)
    }

    /// The bug itself: the label used to follow the folder.
    func testADifferentEmailIsRecordedAndNeverWrittenOverTheLabel() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        let reading = AccountPinPolicy.apply(identity("b@y.com", org: "Y"), to: &a)

        XCTAssertEqual(reading.state, .mismatch)
        XCTAssertTrue(a.isMismatched)
        XCTAssertEqual(a.observedIdentity?.email, "b@y.com")
        XCTAssertEqual(a.cachedIdentity?.email, "a@x.com", "the account is still named by who it is for")
        XCTAssertEqual(a.pinnedIdentity?.email, "a@x.com")
        XCTAssertTrue(reading.startedMismatch)
        XCTAssertFalse(reading.isVerified, "a mismatch is never a login to save")
    }

    func testEmailsCompareWithoutRegardToCaseOrPadding() {
        var a = account(pinned: "Dana@Example.com", cached: "Dana@Example.com")
        let reading = AccountPinPolicy.apply(identity("  dana@example.COM "), to: &a)

        XCTAssertEqual(reading.state, .matchesPin)
        XCTAssertFalse(a.isMismatched)
    }

    func testSignedOutIsNotAMismatch() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        let reading = AccountPinPolicy.apply(nil, to: &a)

        XCTAssertEqual(reading.state, .signedOut)
        XCTAssertFalse(a.isMismatched, "there is no wrong login in a folder with no login")
        XCTAssertNil(a.cachedIdentity, "the label still goes blank, as it always did")
        XCTAssertEqual(a.pinnedIdentity?.email, "a@x.com", "and the pin survives the sign-out")
        XCTAssertFalse(reading.startedMismatch)
        XCTAssertFalse(reading.isVerified)
    }

    /// The guard's own reads (a launch, a resume, a finished turn) must not rewrite the row.
    func testASignedOutReadMayLeaveTheLabelAlone() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        let reading = AccountPinPolicy.apply(nil, to: &a, relabelsWhenSignedOut: false)

        XCTAssertEqual(reading.state, .signedOut)
        XCTAssertFalse(reading.changed)
        XCTAssertEqual(a.cachedIdentity?.email, "a@x.com")
        XCTAssertFalse(a.isMismatched)
    }

    func testAnOrganizationOnlyReadIsSignedOutToo() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        XCTAssertEqual(AccountPinPolicy.apply(identity(nil, org: "Org"), to: &a).state, .signedOut)
        XCTAssertFalse(a.isMismatched)
    }

    func testSigningBackInAsThePinAfterASignOutMatches() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(nil, to: &a)
        XCTAssertEqual(AccountPinPolicy.apply(identity("a@x.com"), to: &a).state, .matchesPin)
    }

    func testAnUnchangedMismatchStartsNothingAndChangesNothing() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(identity("b@y.com", at: 1), to: &a)
        let before = a

        let again = AccountPinPolicy.apply(identity("b@y.com", at: 99), to: &a)

        XCTAssertEqual(again.state, .mismatch)
        XCTAssertFalse(again.startedMismatch, "one occurrence is one announcement")
        XCTAssertFalse(again.changed)
        XCTAssertEqual(a, before, "and the record is not rewritten for a moved clock")
    }

    func testADifferentLoginWhileMismatchedIsANewOccurrence() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(identity("b@y.com"), to: &a)
        let next = AccountPinPolicy.apply(identity("c@z.com"), to: &a)

        XCTAssertTrue(next.startedMismatch)
        XCTAssertEqual(a.observedIdentity?.email, "c@z.com")
    }

    func testThePinnedLoginComingBackEndsTheMismatch() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(identity("b@y.com"), to: &a)
        let back = AccountPinPolicy.apply(identity("a@x.com"), to: &a)

        XCTAssertTrue(back.endedMismatch)
        XCTAssertFalse(a.isMismatched)
        XCTAssertNil(a.observedIdentity)
    }

    func testASignOutAlsoEndsAMismatch() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(identity("b@y.com"), to: &a)
        XCTAssertTrue(AccountPinPolicy.apply(nil, to: &a).endedMismatch)
        XCTAssertFalse(a.isMismatched)
    }

    func testAcceptingRepinsToWhatTheFolderHolds() {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(identity("b@y.com", org: "Y"), to: &a)
        AccountPinPolicy.acceptObserved(&a)

        XCTAssertEqual(a.pinnedIdentity?.email, "b@y.com")
        XCTAssertEqual(a.cachedIdentity?.email, "b@y.com")
        XCTAssertFalse(a.isMismatched)
    }

    /// gemini and opencode have no reader, so every read is nil: nothing to pin, nothing to guard.
    func testAnAgentWithNoIdentityReaderIsNeverPinnedOrMismatched() {
        var a = AgentAccount(agent: .gemini, displayName: "Default", home: URL(fileURLWithPath: "/tmp/g"))
        let reading = AccountPinPolicy.apply(nil, to: &a)
        XCTAssertEqual(reading.state, .signedOut)
        XCTAssertNil(a.pinnedIdentity)
        XCTAssertFalse(a.isMismatched)
    }

    // MARK: - Compatibility

    /// A blob written before the guard existed has neither field.
    func testAnOldAccountBlobDecodesWithNoPin() throws {
        let json = """
        {"id":"\(UUID().uuidString)","agent":"claude","displayName":"Work","home":"file:///tmp/w/",
         "cachedIdentity":{"email":"a@x.com","readAt":0}}
        """
        let decoded = try JSONDecoder().decode(AgentAccount.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.cachedIdentity?.email, "a@x.com")
        XCTAssertNil(decoded.pinnedIdentity)
        XCTAssertNil(decoded.observedIdentity)
        XCTAssertFalse(decoded.isMismatched)
    }

    func testThePinSurvivesAnEncodeAndDecode() throws {
        var a = account(pinned: "a@x.com", cached: "a@x.com")
        AccountPinPolicy.apply(identity("b@y.com"), to: &a)
        let back = try JSONDecoder().decode(AgentAccount.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(back, a)
        XCTAssertTrue(back.isMismatched)
    }

    // MARK: - Migration

    @MainActor private final class StubPreferences: PreferencesPersisting {
        var stored: Preferences?
        private(set) var saved: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { saved = preferences }
    }

    /// An existing account with a cached login pins to it on first load, and one with none is
    /// left to pin at its first read. The pin reaches disk on the launch that made it.
    func testAnExistingAccountPinsToItsCachedIdentityOnLoad() throws {
        let signedIn = account(cached: "a@x.com")
        let notYet = AgentAccount(agent: .claude, displayName: "Later", home: URL(fileURLWithPath: "/tmp/l"))
        let already = account(pinned: "keep@x.com", cached: "other@x.com")
        var loaded = Preferences()
        loaded.storedAccountList = AccountList(entries: [signedIn, notYet, already].map(AccountEntry.account))
        let persistence = StubPreferences()
        persistence.stored = loaded

        let store = PreferencesStore(persistence: persistence)

        XCTAssertEqual(store.account(id: signedIn.id)?.pinnedIdentity?.email, "a@x.com")
        XCTAssertNil(store.account(id: notYet.id)?.pinnedIdentity)
        XCTAssertEqual(store.account(id: already.id)?.pinnedIdentity?.email, "keep@x.com", "an existing pin is never overwritten")
        XCTAssertEqual(persistence.saved?.accounts.first { $0.id == signedIn.id }?.pinnedIdentity?.email, "a@x.com")
    }

    func testAnAccountAddedAlreadySignedInIsPinnedAtOnce() {
        let store = PreferencesStore(persistence: nil)
        let added = account(cached: "a@x.com")
        store.addAccount(added)
        XCTAssertEqual(store.account(id: added.id)?.pinnedIdentity?.email, "a@x.com")
    }

    func testRelocatingRepinsInsteadOfFlaggingTheNewFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(FakeLogins.claudeJSON(email: "b@y.com").utf8).write(to: home.appendingPathComponent(".claude.json"))
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PreferencesStore(persistence: nil)
        let a = account(pinned: "a@x.com", cached: "a@x.com")
        store.preferences.accounts = [a]

        store.relocateAccount(id: a.id, to: home)

        XCTAssertEqual(store.account(id: a.id)?.pinnedIdentity?.email, "b@y.com")
        XCTAssertFalse(store.account(id: a.id)?.isMismatched ?? true)
    }
}
