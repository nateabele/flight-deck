import FleetKit
import GuideKit
import XCTest
@testable import FlightDeck

/// Telling the person that a brief card waits for them. The card is a sheet over Flight Deck's own
/// window, so to someone working in another app it came up in silence, and the agent waited for hours.
@MainActor
final class BriefCardNoticeTests: XCTestCase {
    private final class Notices: Notifying {
        var posted: [(tab: UUID, body: String)] = []
        var up: Set<UUID> = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) { posted.append((sessionID, body)); up.insert(sessionID) }
        func withdraw(sessionID: UUID) { up.remove(sessionID) }
    }

    private static let ready = "Your direction is ready to confirm."

    private var temp: URL!
    private let notices = Notices()
    private var active = false

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("brief notice \(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    private func project(_ name: String) throws -> GuideProject {
        let project = GuideProject(root: temp.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        try Data("# Direction\n".utf8).write(to: project.briefURL)
        return project
    }

    /// A guided store whose person is in another app.
    private func makeStore() -> SessionStore {
        let preferences = PreferencesStore(persistence: nil)
        preferences.guideMode = .guided
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        store.installHomeGuideSkills = { _, _ in true }   // never the real agent homes
        store.promptLifecycleSink = { _ in }
        store.injectorOverride = SpyInjector()
        store.notifier = notices
        store.appIsActive = { [weak self] in self?.active ?? false }
        return store
    }

    private func post(_ project: GuideProject, for tab: UUID?, askers: Set<UUID>, in store: SessionStore) {
        store.briefConfirms.post(project: project.root, tab: tab, askers: askers)
    }

    private func answer(_ store: SessionStore, _ confirmed: Bool) throws {
        store.briefConfirms.resolve(try XCTUnwrap(store.briefConfirms.pending), confirmed: confirmed)
    }

    func testACardTellsThePersonOnceAndIsTakenBackWithTheirAnswer() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        for confirmed in [false, true] {
            notices.posted = []
            post(shop, for: tab, askers: [tab], in: store)
            post(shop, for: tab, askers: [tab], in: store)   // asked again, which joins the card
            XCTAssertEqual(notices.posted.map(\.tab), [tab])
            XCTAssertEqual(notices.posted.map(\.body), [Self.ready])
            XCTAssertEqual(notices.up, [tab])
            try answer(store, confirmed)
            XCTAssertEqual(notices.up, [])
        }
        // Agreed to already, so no card and nothing to say.
        notices.posted = []
        post(shop, for: tab, askers: [tab], in: store)
        XCTAssertTrue(notices.posted.isEmpty)
    }

    func testNothingIsPostedToAPersonAtTheApp() throws {
        active = true
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        post(shop, for: tab, askers: [tab], in: store)
        XCTAssertTrue(notices.posted.isEmpty)
        XCTAssertEqual(store.sidebarStatus(for: tab)?.activity, .waiting)
    }

    func testClosingTheTabTakesItsNoticeBack() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        post(shop, for: tab, askers: [tab], in: store)
        XCTAssertEqual(notices.up, [tab])
        store.closeSession(tab)
        store.withdrawOrphanedBriefs()   // `FleetService` calls it on a tab's closing
        XCTAssertEqual(notices.up, [])
        XCTAssertNil(store.sidebarStatus(for: tab))
    }

    /// A tab has one notification. The agent's own dialog takes it over, and when that is answered the card
    /// still waits, so its notice comes back instead of both being gone.
    func testTheAgentsOwnDialogTakesTheNoticeOnlyWhileItIsOpen() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        store.applyRegistryForTesting([tab: SessionStatus(activity: .busy)])
        post(shop, for: tab, askers: [tab], in: store)
        for status in [SessionStatus(activity: .idle), SessionStatus(activity: .waiting, waitingFor: "permission prompt"), SessionStatus(activity: .busy)] {
            store.applyRegistryForTesting([tab: status])
        }
        XCTAssertEqual(notices.posted.map(\.body), [Self.ready, "Waiting for you — permission prompt", Self.ready])
        XCTAssertEqual(notices.up, [tab])
    }

    /// Nobody answers, and the card goes all the same. Its notice would have called the person back to
    /// nothing, and the tab would have looked as if it waited for good.
    func testACardThatClosesByItselfTakesItsNoticeAndItsMarkWithIt() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        let endings: [(String, () throws -> Void)] = [
            ("deleted", { try FileManager.default.removeItem(at: shop.briefURL) }),
            ("too long to show", { try Data(repeating: 0x61, count: BriefRequest.maxBytes + 1).write(to: shop.briefURL) }),
            ("not text", { try Data([0xFF, 0xFE, 0x00]).write(to: shop.briefURL) }),
            ("confirmed elsewhere", { try Brief.confirm(in: shop, via: "plan-approval", now: Date()) }),
        ]
        for (name, end) in endings {
            try? FileManager.default.removeItem(at: shop.confirmationURL)
            try Data("# Direction\n".utf8).write(to: shop.briefURL)
            post(shop, for: tab, askers: [tab], in: store)
            XCTAssertEqual(notices.up, [tab], name)
            XCTAssertEqual(store.sidebarStatus(for: tab)?.activity, .waiting, name)
            try end()
            for _ in 0..<2 { store.briefConfirms.check() }   // one that cannot be shown is looked at twice
            XCTAssertNil(store.briefConfirms.pending, name)
            XCTAssertEqual(notices.up, [], name)
            XCTAssertNil(store.sidebarStatus(for: tab), name)
        }
    }

    /// It is the same card with other words on it, and the person has been told of it.
    func testACardWhoseTextChangedStillWaitsAndIsNotToldAgain() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        post(shop, for: tab, askers: [tab], in: store)
        let changes: [(String, () throws -> Void)] = [
            ("asked again", { [self] in post(shop, for: tab, askers: [tab], in: store) }),
            ("answered for the old text", { [self] in try answer(store, true) }),
        ]
        for (name, change) in changes {
            let card = try XCTUnwrap(store.briefConfirms.pending)
            try Data("# \(name)\n".utf8).write(to: shop.briefURL)
            try change()
            let now = try XCTUnwrap(store.briefConfirms.pending, name)
            XCTAssertEqual(now.id, card.id, name)
            XCTAssertNotEqual(now.digest, card.digest, name)
            XCTAssertEqual(notices.posted.count, 1, name)
            XCTAssertEqual(notices.up, [tab], name)
            XCTAssertEqual(store.sidebarStatus(for: tab)?.activity, .waiting, name)
        }
    }

    /// The tab's one notification is then about the dialog, which still waits when the card is gone.
    func testACardThatComesOrGoesBehindTheAgentsOwnDialogLeavesItsNotice() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        store.applyRegistryForTesting([tab: SessionStatus(activity: .waiting, waitingFor: "permission prompt")])
        let dialog = "Waiting for you — permission prompt"
        post(shop, for: tab, askers: [tab], in: store)
        XCTAssertEqual(notices.posted.map(\.body), [dialog])
        try Brief.confirm(in: shop, via: "plan-approval", now: Date())
        store.briefConfirms.check()
        XCTAssertNil(store.briefConfirms.pending)
        XCTAssertEqual(notices.posted.map(\.body), [dialog])
        XCTAssertEqual(notices.up, [tab])
    }

    /// An OpenCode server's commands do not say which tab they are for. Somebody still has to be told.
    func testACardFromAnUnknownTabIsToldForOneOfThoseThatMayHaveAsked() throws {
        let store = makeStore(), shop = try project("shop")
        let first = store.newSession(in: shop.root).id, second = store.newSession(in: shop.root).id
        post(shop, for: nil, askers: [first, second], in: store)
        XCTAssertEqual(notices.posted.map(\.tab), [first])
    }

    /// A second project's card waits its turn behind the first, and its person is the same one.
    func testACardBehindAnotherIsToldToo() throws {
        let store = makeStore(), shop = try project("shop"), club = try project("club")
        let one = store.newSession(in: shop.root).id, two = store.newSession(in: club.root).id
        post(shop, for: one, askers: [one], in: store)
        post(club, for: two, askers: [two], in: store)
        XCTAssertEqual(notices.posted.map(\.tab), [one, two])
        try answer(store, true)
        XCTAssertEqual(notices.up, [two])
    }

    func testTheSidebarShowsThatTheTabWaitsAndTheAgentsStatusIsLeftAlone() throws {
        let store = makeStore(), shop = try project("shop"), tab = store.newSession(in: shop.root).id
        let repo = try XCTUnwrap(store.repos.first)
        store.applyRegistryForTesting([tab: SessionStatus(activity: .busy)])
        XCTAssertEqual(store.sidebarStatus(for: tab)?.activity, .busy)

        var redrawn = 0
        let watching = store.objectWillChange.sink { redrawn += 1 }
        defer { watching.cancel() }
        post(shop, for: tab, askers: [tab], in: store)
        XCTAssertGreaterThan(redrawn, 0, "the sidebar observes the store, not the queue")
        XCTAssertEqual(store.sidebarStatus(for: tab)?.tooltip, "Waiting for you — confirm the direction")
        XCTAssertEqual(store.tally(for: repo).waitingTabs, 1, "a closed project says so too")
        XCTAssertEqual(store.status(for: tab)?.activity, .busy, "what is typed into the tab still goes by the agent's own")

        // The agent's own question comes first: it names what is asked in the terminal.
        store.applyRegistryForTesting([tab: SessionStatus(activity: .waiting, waitingFor: "permission prompt")])
        XCTAssertEqual(store.sidebarStatus(for: tab)?.waitingFor, "permission prompt")

        store.applyRegistryForTesting([tab: SessionStatus(activity: .busy)])
        try answer(store, false)
        XCTAssertEqual(store.sidebarStatus(for: tab)?.activity, .busy)
    }
}
