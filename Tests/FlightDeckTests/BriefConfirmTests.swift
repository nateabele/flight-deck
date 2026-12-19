import FleetKit
import GuideKit
import Network
import AppKit
import XCTest
@testable import FlightDeck

/// The card that confirms the direction brief for an agent with no plan approval: the queue behind
/// it, which project a request may name, and the request over the real control socket.
@MainActor
final class BriefConfirmTests: XCTestCase {
    private var temp: URL!
    private var sockets: [String] = []
    /// What is typed into any tab.
    private let spy = SpyInjector()

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("brief card \(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
        sockets.forEach { unlink($0) }
    }

    // MARK: Fixture

    /// A project folder, holding a brief unless `brief` is nil.
    private func project(_ name: String, brief: String? = "# Direction\n\nA shop for cards.\n") throws -> GuideProject {
        let project = GuideProject(root: temp.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        if let brief { try write(brief, to: project) }
        return project
    }

    /// A git worktree of `project` with its own copy of the brief, as git lays the two out on the disk.
    private func worktree(_ name: String, of project: GuideProject) throws -> GuideProject {
        let tree = try self.project(name), git = project.root.appendingPathComponent(".git/worktrees/feat")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: git.appendingPathComponent("commondir"))
        try Data("gitdir: \(git.path)\n".utf8).write(to: tree.root.appendingPathComponent(".git"))
        return tree
    }

    private func write(_ brief: String, to project: GuideProject) throws { try Data(brief.utf8).write(to: project.briefURL) }

    private func wroteNothing(_ project: GuideProject) -> Bool {
        !FileManager.default.fileExists(atPath: project.confirmationURL.path)
    }

    private func ask(_ queue: BriefConfirmQueue, _ project: GuideProject, askers: Set<UUID> = []) -> Task<Bool, Error> {
        Task { try await queue.request(project: project.root, askers: askers) }
    }

    /// The person's answer to the card they see.
    private func respond(_ queue: BriefConfirmQueue, _ confirmed: Bool) throws {
        queue.resolve(try XCTUnwrap(queue.pending), confirmed: confirmed)
    }

    private func until(_ what: String, seconds: TimeInterval = 3, _ holds: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !holds(), Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(holds(), what)
    }

    // MARK: The queue

    func testConfirmingWritesACardConfirmation() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let answer = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        XCTAssertEqual(queue.pending?.project.path, shop.root.path)
        XCTAssertEqual(queue.pending?.markdown, "# Direction\n\nA shop for cards.\n")
        try respond(queue, true)
        let confirmed = try await answer.value
        XCTAssertTrue(confirmed)
        XCTAssertNil(queue.pending)
        guard case .confirmed(let confirmation) = Brief.state(in: shop) else { return XCTFail("\(Brief.state(in: shop))") }
        XCTAssertEqual(confirmation.via, "card")
    }

    func testKeepEditingWritesNothing() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let answer = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        try respond(queue, false)
        let confirmed = try await answer.value
        XCTAssertFalse(confirmed)
        XCTAssertNil(queue.pending)
        XCTAssertTrue(wroteNothing(shop))
    }

    func testASecondRequestWaitsForTheFirst() async throws {
        let queue = BriefConfirmQueue(), first = try project("first"), second = try project("second", brief: "two")
        let one = ask(queue, first)
        await until("the first card is up") { queue.pending != nil }
        let two = ask(queue, second)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(queue.pending?.project.path, first.root.path)
        try respond(queue, false)
        let a = try await one.value
        XCTAssertFalse(a)
        XCTAssertEqual(queue.pending?.project.path, second.root.path, "the next card follows the answer")
        XCTAssertEqual(queue.pending?.markdown, "two")
        try respond(queue, true)
        let b = try await two.value
        XCTAssertTrue(b)
        XCTAssertTrue(wroteNothing(first))
        XCTAssertTrue(Brief.state(in: second).isConfirmed)
    }

    /// The person agreed to the text on the card, never to one written while they read.
    func testABriefThatChangedIsShownAgainAndNotConfirmed() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop", brief: "free to run")
        let answer = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        let shown = try XCTUnwrap(queue.pending)
        XCTAssertNil(shown.notice)
        try write("500 a month", to: shop)
        try respond(queue, true)
        XCTAssertTrue(wroteNothing(shop), "the new text was never read")
        XCTAssertEqual(queue.pending?.id, shown.id, "the same card, not a second one")
        XCTAssertEqual(queue.pending?.markdown, "500 a month")
        XCTAssertNotNil(queue.pending?.notice, "the person is told why the card is still up")
        try respond(queue, true)
        let confirmed = try await answer.value
        XCTAssertTrue(confirmed)
        XCTAssertTrue(Brief.state(in: shop).isConfirmed)
    }

    /// The second click of a double click, or a sheet still closing, arrives once the next card is up.
    func testAStaleAnswerLeavesTheNextCardAlone() async throws {
        for stale in [true, false] {
            let queue = BriefConfirmQueue(), first = try project("first-\(stale)"), second = try project("second-\(stale)", brief: "two")
            let one = ask(queue, first)
            await until("the first card is up") { queue.pending != nil }
            let two = ask(queue, second)
            for _ in 0..<20 { await Task.yield() }
            let shown = try XCTUnwrap(queue.pending)
            queue.resolve(shown, confirmed: true)
            _ = try await one.value
            queue.resolve(shown, confirmed: stale)
            XCTAssertEqual(queue.pending?.markdown, "two", "never read, so still up")
            XCTAssertTrue(wroteNothing(second))
            two.cancel()
        }
    }

    /// An answer is to the text its sheet showed, even when the card has moved on to a newer one.
    func testAnAnswerConfirmsOnlyTheTextItWasGivenFor() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop", brief: "free")
        let asking = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        let shown = try XCTUnwrap(queue.pending)
        try write("500 a month", to: shop)
        queue.resolve(shown, confirmed: true)
        queue.resolve(shown, confirmed: true)
        XCTAssertTrue(wroteNothing(shop), "the double click was on the old text")
        XCTAssertEqual(queue.pending?.markdown, "500 a month")
        asking.cancel()
    }

    func testABriefDeletedUnderTheCardIsNoBrief() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let answer = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        try FileManager.default.removeItem(at: shop.briefURL)
        try respond(queue, true)
        let result = await answer.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? BriefError, .noBrief) }
        XCTAssertNil(queue.pending)
        XCTAssertTrue(wroteNothing(shop))
    }

    /// Two asks for one brief are one question: the second is answered by the first's confirmation.
    func testABriefAlreadyConfirmedAsksNothing() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        try Brief.confirm(in: shop, via: "plan-approval", now: Date())
        let confirmed = try await ask(queue, shop).value
        XCTAssertTrue(confirmed)
        XCTAssertNil(queue.pending)
    }

    func testACancelledRequestLeavesItsCard() async throws {
        let queue = BriefConfirmQueue(), first = try project("first"), second = try project("second", brief: "two")
        let one = ask(queue, first)
        await until("the first card is up") { queue.pending != nil }
        let two = ask(queue, second)
        for _ in 0..<20 { await Task.yield() }
        for task in [one, two] {
            task.cancel()
            let stopped = await task.result
            XCTAssertThrowsError(try stopped.get()) { XCTAssertTrue($0 is CancellationError) }
        }
        XCTAssertEqual(queue.pending?.project.path, first.root.path)
        try respond(queue, true)
        XCTAssertEqual(queue.pending?.project.path, second.root.path, "the one still waiting its turn was kept too")
    }

    // MARK: The text

    private func shown(_ brief: String) -> String { BriefText.rendered(brief).string }

    /// Markdown has places to put text that its renderer drops, and the person would confirm it unseen.
    func testTheCardShowsTheBriefsSource() {
        let brief = """
            # Cost
            [x]: https://a.b "500 a month"
            [](https://hidden.example/500-a-month)
            [free](https://a.b "then 500 a month") **now** <!-- not later -->
              - one &amp; `two`
            2. ![logo](c.png)
            \\*not bold\\*
            """
        XCTAssertEqual(shown(brief), brief)
        XCTAssertEqual(shown("a\r\nb\rc\n"), "a\nb\nc\n")
    }

    func testOnlyHeadingsAndListMarkersAreStyled() {
        let text = BriefText.rendered("# Cost\n- **Free** [to](https://a.b) start\n#tag\n-5 degrees\n")
        var styled: [String] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            XCTAssertEqual(Set(attributes.keys), [.font, .foregroundColor], "no links, and nothing attached")
            if attributes[.font] as? NSFont != .preferredFont(forTextStyle: .callout) || attributes[.foregroundColor] as? NSColor != .labelColor {
                styled.append(text.attributedSubstring(from: range).string)
            }
        }
        XCTAssertEqual(styled, ["# Cost", "-"])
    }

    /// Text can be reordered or carried in characters that draw nothing.
    func testCharactersThatDrawNothingAreSpelledOut() {
        XCTAssertEqual(shown("20\u{202E}05 a month"), "20‹U+202E›05 a month")
        XCTAssertEqual(shown("a\u{200B}b\u{2066}c\u{0007}d\u{FEFF}e\u{3164}f\u{E0041}g\u{00AD}h"),
                       "a‹U+200B›b‹U+2066›c‹U+0007›d‹U+FEFF›e‹U+3164›f‹U+E0041›g‹U+00AD›h")
        XCTAssertEqual(shown("ship it ❤️\tnow 5️⃣"), "ship it ❤️\tnow 5️⃣", "the mark that makes a heart an emoji hides nothing")
        XCTAssertEqual(shown("\u{FE0F}a\u{FE0F}b\u{FE0E}5\u{FE0F}6❤\u{FE0F}\u{FE0F}\u{FFFC}"),
                       "‹U+FE0F›a‹U+FE0F›b‹U+FE0E›5‹U+FE0F›6❤\u{FE0F}‹U+FE0F›‹U+FFFC›", "with no emoji before it, it is only hidden")
    }

    /// Every character of the brief is on the card, in order, whatever the brief is.
    func testEveryCharacterOfAnyBriefIsShown() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["# ", "## ", "- ", "* ", "1. ", "[", "]", "(", ")", "](", "]: ", "<!--", "-->", "\"", "'", "`", "```", "**", "_", "\\", "&amp;", "<b>",
                      "https://a.b/c", "500", "free", "é", "漢", "עברית", "😀", " ", "  ", "\n", "\n\n", "\r\n", "\t", "|", "~~", "![", "{", "}", "$"]
        for _ in 0..<500 {
            let brief = (0..<Int.random(in: 1...40, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            let solid = { (text: String) in String(text.unicodeScalars.filter { !$0.properties.isWhitespace }) }
            XCTAssertEqual(solid(shown(brief)), solid(brief), brief.debugDescription)
        }
    }

    // MARK: Which project

    private func store(guided: Set<String>) -> SessionStore {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.storedProjectSettings = Dictionary(uniqueKeysWithValues: guided.map { ($0, ProjectSettings(guided: true)) })
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        store.installHomeGuideSkills = { _, _ in true }   // never the real agent homes
        store.promptLifecycleSink = { _ in }
        store.injectionSettle = { $0() }
        store.injectorOverride = spy
        return store
    }

    func testOnlyAnOpenGuidedProjectIsAskedAbout() throws {
        let shop = try project("shop"), plain = try project("plain"), closed = try project("closed")
        let store = store(guided: [shop.root.path, closed.root.path])
        let tab = store.newSession(in: shop.root)
        store.newSession(in: plain.root)

        XCTAssertEqual(store.briefProject(at: shop.root.path), .success(BriefProject(root: shop.root, askers: [tab.id])))
        let inside = shop.root.appendingPathComponent("src/app")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        XCTAssertEqual(store.briefProject(at: inside.path), .success(BriefProject(root: shop.root, askers: [tab.id])))
        XCTAssertEqual(store.briefProject(at: plain.root.path), .failure(.notGuided(plain.root)))
        XCTAssertEqual(store.briefProject(at: closed.root.path), .failure(.notOpen(closed.root)))
        XCTAssertEqual(store.briefProject(at: temp.path), .failure(.notOpen(URL(fileURLWithPath: temp.path, isDirectory: true))))
    }

    /// A project with no brief yet, below a folder that has one. The card would have shown that folder's
    /// brief, and Confirm would have written beside it.
    func testABriefAboveTheProjectIsNotAskedAbout() throws {
        let work = try project("work"), app = work.root.appendingPathComponent("app", isDirectory: true)
        let inside = app.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let store = store(guided: [work.root.path, app.path])
        let tab = store.newSession(in: app)
        for path in [app.path, inside.path] {
            XCTAssertEqual(store.briefProject(at: path), .success(BriefProject(root: app, askers: [tab.id])), path)
        }
        let outer = store.newSession(in: work.root)
        XCTAssertEqual(store.briefProject(at: app.path), .success(BriefProject(root: app, askers: [tab.id])))
        XCTAssertEqual(store.briefProject(at: work.root.path), .success(BriefProject(root: work.root, askers: [outer.id])))
    }

    /// An agent working in a worktree with its own brief is gated by that one, so that is the one it confirms.
    func testATabsWorktreeWithItsOwnBriefBelongsToItsProject() throws {
        let shop = try project("shop"), worktree = try worktree("elsewhere/shop-login", of: shop)
        let store = store(guided: [shop.root.path])
        let tab = store.newSession(in: shop.root, transcriptDirectory: worktree.root.path)
        store.newSession(in: shop.root)
        XCTAssertEqual(store.briefProject(at: worktree.root.path), .success(BriefProject(root: worktree.root, askers: [tab.id])))
    }

    /// Narrowed to its own session, a tab may not put another project's card in front of the person.
    func testANarrowedTabAsksOnlyForItsOwnProject() throws {
        let shop = try project("shop"), other = try project("other")
        let store = store(guided: [shop.root.path, other.root.path])
        let tab = store.newSession(in: shop.root)
        store.newSession(in: other.root)
        XCTAssertEqual(store.briefProject(at: other.root.path, caller: tab.id, ownProjectOnly: true), .failure(.outOfScope))
        XCTAssertEqual(store.briefProject(at: shop.root.path, caller: tab.id, ownProjectOnly: true),
                       .success(BriefProject(root: shop.root, askers: [tab.id])))
        XCTAssertEqual(store.briefProject(at: other.root.path, caller: tab.id),
                       .success(BriefProject(root: other.root, askers: [tab.id])))
    }

    // MARK: Scope and wire

    func testTheCardIsScopedLikeTheAccountPicker() {
        let request = FleetRequest.guideConfirmBrief(project: "/p", wait: true), me = UUID()
        XCTAssertTrue(ControlScope.permits(request, level: .full, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(request, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(request, level: .readOnly, caller: .session(me)), "it puts a window up and leads to a write")
        XCTAssertFalse(ControlScope.permits(request, level: .ownSession, caller: .invalid))
        XCTAssertFalse(ControlScope.permits(request, level: .full, caller: .intakeRunner(UUID())))
        XCTAssertTrue(ControlScope.permits(request, level: .readOnly, caller: .human))
    }

    func testTheRequestAndItsReplyRoundTrip() throws {
        for request in [FleetRequest.guideConfirmBrief(project: "/a b", wait: true), .guideConfirmBrief(project: "/p", wait: false)] {
            XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)
        }
        let json = String(decoding: try JSONEncoder().encode(FleetRequest.guideConfirmBrief(project: "p", wait: true)), as: UTF8.self)
        XCTAssertTrue(json.contains("\"op\":\"guide.confirmBrief\""), json)
        let frame = ServerFrame.briefConfirmed(cid: 6, confirmed: false)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
        XCTAssertEqual(frame.correlationID, 6)
        XCTAssertFalse(frame.continuesStream)
        let waiting = ServerFrame.briefWaiting(cid: 7, tellsTab: true)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(waiting)), waiting)
        XCTAssertEqual(waiting.correlationID, 7)
        XCTAssertTrue(waiting.continuesStream, "the answer is still to come")
    }

    // MARK: Over the real control socket

    /// One local connection, kept open, whose replies a test awaits by the `cid` it sent.
    private final class Connection {
        private let client: FleetClient
        /// The frame that ended each request, and the last one before it.
        private(set) var replies: [Int: ServerFrame] = [:]
        private(set) var progress: [Int: ServerFrame] = [:]
        private(set) var ready = false

        init(to path: String, caller: String? = nil) {
            client = FleetClient(localCaller: caller)
            client.onFrame = { [weak self] frame in
                if case .snapshot = frame { self?.ready = true }
                guard let cid = frame.correlationID else { return }
                if frame.continuesStream { self?.progress[cid] = frame } else { self?.replies[cid] = frame }
            }
            client.connect(toLocal: path, lastSeq: 0)
        }

        func send(_ request: FleetRequest) -> Int { client.send(request) }
        func close() { client.disconnect() }
    }

    private func standUp(_ store: SessionStore) async throws -> (FleetTestHarness, String) {
        let harness = FleetTestHarness(store: store), path = "/tmp/fdbrief-\(UUID().uuidString.prefix(8)).sock"
        sockets.append(path)
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        return (harness, path)
    }

    private func connect(_ path: String, caller: String? = nil) async -> Connection {
        let connection = Connection(to: path, caller: caller)
        await until("connected") { connection.ready }
        return connection
    }

    func testTheSocketAnswersOthersWhileThePersonReads() async throws {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        store.newSession(in: shop.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        let asking = await connect(path), other = await connect(path)
        defer { asking.close(); other.close() }

        let card = asking.send(.guideConfirmBrief(project: shop.root.path, wait: true))
        await until("the card is up") { store.briefConfirms.pending != nil }
        let sameLine = asking.send(.recentlyClosed), otherLine = other.send(.recentlyClosed)
        await until("both connections are still served") { asking.replies[sameLine] != nil && other.replies[otherLine] != nil }
        XCTAssertNil(asking.replies[card], "nothing is answered before the person does")
        XCTAssertEqual(asking.progress[card], .briefWaiting(cid: card, tellsTab: false))

        try respond(store.briefConfirms, true)
        await until("answered") { asking.replies[card] != nil }
        XCTAssertEqual(asking.replies[card], .briefConfirmed(cid: card, confirmed: true))
        XCTAssertTrue(Brief.state(in: shop).isConfirmed)
    }

    private static let confirmedLine = "Flight Deck guide: the person confirmed the direction. Continue with the work. When the product answers on this Mac, run `fd-guide show` with its address: the person sees it only there."
    private static let changeLine = "Flight Deck guide: the person wants to change the direction. Ask them what to change."

    /// A guided project with an idle tab, served on a socket.
    private struct Served {
        let shop: GuideProject, store: SessionStore, tab: UUID, harness: FleetTestHarness, path: String, caller: String
    }

    private func serve(_ activity: SessionActivity = .idle) async throws -> Served {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        let tab = store.newSession(in: shop.root).id
        store.applyRegistryForTesting([tab: SessionStatus(activity: activity)])
        spy.events.removeAll()
        let (harness, path) = try await standUp(store)
        return Served(shop: shop, store: store, tab: tab, harness: harness, path: path,
                      caller: ControlEnvironment.token(for: tab, secret: harness.service.controlSecret))
    }

    /// Asks as the tab's agent does, then loses the command to the agent's time limit.
    private func askAndTimeOut(_ served: Served, caller: String?) async {
        let asking = await connect(served.path, caller: caller)
        let sent = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
        await until("the card is up") { served.store.briefConfirms.pending != nil }
        // A round trip on the same connection: the request before it has been taken.
        let after = asking.send(.recentlyClosed)
        await until("served") { asking.replies[after] != nil }
        asking.close()
        _ = sent
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// The person may read for longer than an agent lets a command run.
    func testStoppingTheWaitKeepsTheCard() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        await askAndTimeOut(served, caller: served.caller)
        XCTAssertNotNil(served.store.briefConfirms.pending)
        try respond(served.store.briefConfirms, true)
        XCTAssertTrue(Brief.state(in: served.shop).isConfirmed)
        XCTAssertNil(served.store.briefConfirms.pending)
    }

    func testASecondRequestForTheBriefJoinsItsCard() async throws {
        let served = try await serve(.busy)
        defer { served.harness.service.stop() }
        for confirmed in [false, true] {
            let first = await connect(served.path, caller: served.caller), second = await connect(served.path)
            let one = first.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
            await until("the card is up") { served.store.briefConfirms.pending != nil }
            let card = served.store.briefConfirms.pending?.id
            let two = second.send(.guideConfirmBrief(project: served.shop.root.path, wait: true)), after = second.send(.recentlyClosed)
            await until("the second was taken") { second.replies[after] != nil }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(served.store.briefConfirms.pending?.id, card)
            try respond(served.store.briefConfirms, confirmed)
            XCTAssertNil(served.store.briefConfirms.pending, "one answer, one card")
            await until("both answered") {
                first.replies[one] == .briefConfirmed(cid: one, confirmed: confirmed) && second.replies[two] == .briefConfirmed(cid: two, confirmed: confirmed)
            }
            first.close(); second.close()
        }
        XCTAssertEqual(spy.sent, [])
    }

    func testAnAnswerNobodyWaitsForIsToldToTheTabOnce() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        for (confirmed, line) in [(false, Self.changeLine), (true, Self.confirmedLine)] {
            spy.events.removeAll()
            // Asked twice and stopped twice, which is still one question.
            await askAndTimeOut(served, caller: served.caller)
            await askAndTimeOut(served, caller: served.caller)
            try respond(served.store.briefConfirms, confirmed)
            XCTAssertEqual(spy.sent, [line])
            XCTAssertNil(served.store.briefConfirms.pending)
        }
    }

    /// The route of any other message: held while the composer cannot take it, never typed over a draft.
    func testAnAnswerToldToATabThatCannotTakeItYetIsQueued() async throws {
        let served = try await serve(.busy)
        defer { served.harness.service.stop() }
        spy.typeDraft(["half a thought", "and the rest"])
        await askAndTimeOut(served, caller: served.caller)
        try respond(served.store.briefConfirms, true)
        XCTAssertEqual(spy.sent, [])
        XCTAssertEqual(served.store.promptQueue[served.tab]?.map(\.text), [Self.confirmedLine])
    }

    /// The command hears it, so the tab must not hear it again: also when an earlier command gave up.
    func testAnAnswerSomeoneWaitsForIsNotToldToTheTab() async throws {
        let served = try await serve(.busy)
        defer { served.harness.service.stop() }
        await askAndTimeOut(served, caller: served.caller)
        let asking = await connect(served.path, caller: served.caller)
        defer { asking.close() }
        let cid = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true)), after = asking.send(.recentlyClosed)
        await until("taken") { asking.replies[after] != nil }
        try await Task.sleep(for: .milliseconds(50))
        try respond(served.store.briefConfirms, true)
        await until("answered") { asking.replies[cid] == .briefConfirmed(cid: cid, confirmed: true) }
        XCTAssertEqual(spy.sent, [])
        XCTAssertNil(served.store.promptQueue[served.tab])
    }

    /// Codex gives a slow command back to the agent and keeps it running. The turn ends, the command
    /// stays connected, and what it prints is read by nobody.
    func testAnAnswerIsToldToATabWhoseTurnEndedWithItsCommandStillRunning() async throws {
        for confirmed in [false, true] {
            let served = try await serve(.busy)
            defer { served.harness.service.stop() }
            try? FileManager.default.removeItem(at: served.shop.confirmationURL)
            let asking = await connect(served.path, caller: served.caller)
            defer { asking.close() }
            let cid = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
            await until("the card is up") { served.store.briefConfirms.pending != nil }
            served.store.applyRegistryForTesting([served.tab: SessionStatus(activity: .idle)])
            try respond(served.store.briefConfirms, confirmed)
            XCTAssertEqual(spy.sent, [confirmed ? Self.confirmedLine : Self.changeLine])
            await until("the command ends too") { asking.replies[cid] == .briefConfirmed(cid: cid, confirmed: confirmed) }
        }
    }

    /// The card cannot show the brief any more, so whoever waits for the answer hears why.
    func testABriefThatCannotBeShownAnyMoreWithdrawsItsCard() async throws {
        let served = try await serve(.busy)
        defer { served.harness.service.stop() }
        let asking = await connect(served.path, caller: served.caller)
        defer { asking.close() }
        for (spoil, code) in [({ try FileManager.default.removeItem(at: served.shop.briefURL) }, "no_brief"),
                              ({ try self.write(String(repeating: "a", count: 32 * 1024 + 1), to: served.shop) }, "brief_too_long")] as [(() throws -> Void, String)] {
            try write("a brief", to: served.shop)
            let cid = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
            await until("the card is up") { served.store.briefConfirms.pending != nil }
            try spoil()
            await until("withdrawn", seconds: 5) { served.store.briefConfirms.pending == nil }
            await until("answered") { asking.replies[cid] != nil }
            guard case .err(_, code, let sentence?)? = asking.replies[cid] else { return XCTFail("\(String(describing: asking.replies[cid]))") }
            XCTAssertTrue(sentence.hasSuffix("."), sentence)
        }
        XCTAssertEqual(spy.sent, [], "its command heard")
    }

    func testATabHearsWhyItsCardWasWithdrawn() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        for (spoil, reason) in [({ try FileManager.default.removeItem(at: served.shop.briefURL) }, "is gone"),
                                ({ try self.write(String(repeating: "a", count: 32 * 1024 + 1), to: served.shop) }, "longer than 32 KB")] as [(() throws -> Void, String)] {
            spy.events.removeAll()
            try write("a brief", to: served.shop)
            await askAndTimeOut(served, caller: served.caller)
            try spoil()
            await until("withdrawn", seconds: 5) { served.store.briefConfirms.pending == nil }
            XCTAssertEqual(spy.sent.count, 1)
            XCTAssertTrue(spy.sent.first?.hasPrefix(GuideGate.followUpPrefix) == true && spy.sent.first?.contains(reason) == true, "\(spy.sent)")
        }
    }

    /// An agent that saves by deleting and writing again has not withdrawn anything.
    func testABriefRewrittenInPlaceKeepsItsCard() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let asking = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        try FileManager.default.removeItem(at: shop.briefURL)
        queue.check()
        XCTAssertNotNil(queue.pending)
        try write("again", to: shop)
        queue.check()
        try FileManager.default.removeItem(at: shop.briefURL)
        queue.check()
        XCTAssertNotNil(queue.pending, "only two misses in a row count")
        asking.cancel()
    }

    func testABriefConfirmedElsewhereClosesItsCard() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let asking = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        try Brief.confirm(in: shop, via: "plan-approval", now: Date())
        await until("closed", seconds: 5) { queue.pending == nil }
        if queue.pending != nil { asking.cancel() }
        let confirmed = try await asking.value
        XCTAssertTrue(confirmed)
    }

    /// The agent changed the brief and asked again, so the old text is not worth an answer.
    func testAskingAgainShowsTheTextAsItIsNow() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop", brief: "free")
        let one = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        let shown = try XCTUnwrap(queue.pending)
        queue.post(project: shop.root, tab: nil, askers: [])
        XCTAssertEqual(queue.pending, shown, "the same text is left alone")
        try write("500 a month", to: shop)
        queue.post(project: shop.root, tab: nil, askers: [])
        XCTAssertEqual(queue.pending?.markdown, "500 a month")
        XCTAssertEqual(queue.pending?.id, shown.id)
        XCTAssertNotNil(queue.pending?.notice)
        one.cancel()
    }

    func testAnAnswerToAPlainShellIsToldToNobody() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        await askAndTimeOut(served, caller: nil)
        XCTAssertNotNil(served.store.briefConfirms.pending)
        try respond(served.store.briefConfirms, true)
        XCTAssertEqual(spy.sent, [])
        XCTAssertNil(served.store.promptQueue[served.tab])
    }

    func testClosingTheTabWithdrawsACardNobodyWaitsFor() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        served.store.newSession(in: served.shop.root)
        await askAndTimeOut(served, caller: served.caller)
        XCTAssertNotNil(served.store.briefConfirms.pending)
        served.store.closeSession(served.tab)
        await until("withdrawn") { served.store.briefConfirms.pending == nil }
        XCTAssertEqual(spy.sent, [])
    }

    func testAProjectNoLongerGuidedWithdrawsItsCard() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        await askAndTimeOut(served, caller: served.caller)
        XCTAssertNotNil(served.store.briefConfirms.pending)
        served.store.preferences?.preferences.storedProjectSettings = [served.shop.root.path: ProjectSettings(guided: false)]
        await until("withdrawn") { served.store.briefConfirms.pending == nil }
        XCTAssertEqual(spy.sent, [])
    }

    /// Leaving the worktree whose brief it asked about is neither closing the tab nor leaving guided mode.
    func testATabThatMovesOnKeepsItsCard() async throws {
        let shop = try project("shop"), worktree = try worktree("elsewhere/shop-login", of: shop)
        let store = store(guided: [shop.root.path])
        let tab = store.newSession(in: shop.root, transcriptDirectory: worktree.root.path), other = store.newSession(in: shop.root)
        let (harness, _) = try await standUp(store)
        defer { harness.service.stop() }
        let asked = try store.briefProject(at: worktree.root.path, caller: tab.id).get()
        store.briefConfirms.post(project: asked.root, tab: tab.id, askers: asked.askers)
        store.applyRegistry([1: .init(pid: 1, sessionID: tab.pinnedConversationID, activity: .idle, waitingFor: nil,
                                        startedAt: 1, cwd: shop.root.path, procStart: "start")])
        XCTAssertEqual(store.session(for: tab.id)?.transcriptDirectory, shop.root.path)
        store.closeSession(other.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(store.briefConfirms.pending)
        store.closeSession(tab.id)
        await until("withdrawn") { store.briefConfirms.pending == nil }
    }

    func testABriefConfirmedAlreadyIsAnsweredAtOnce() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        try Brief.confirm(in: served.shop, via: "plan-approval", now: Date())
        let asking = await connect(served.path, caller: served.caller)
        defer { asking.close() }
        let cid = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
        await until("answered") { asking.replies[cid] != nil }
        XCTAssertEqual(asking.replies[cid], .briefConfirmed(cid: cid, confirmed: true))
        XCTAssertNil(served.store.briefConfirms.pending)
        XCTAssertEqual(spy.sent, [])
    }

    /// Nobody's message: not the person's, and not the one redirect the gate allows itself, which
    /// would leave it silent for all the work that follows a confirmation.
    func testTheGateCountsAToldAnswerAsNobodys() {
        let failures = [BriefError.noBrief, BriefUnshowable.tooLong, BriefUnshowable.notText] as [Error]
        for line in [Self.confirmedLine, Self.changeLine] + failures.map({ BriefAnswer.message(for: .failure($0)) }) {
            let records = ["Build me a shop", line].enumerated().map {
                SourceLine(offset: $0.offset * 1000, text: #"{"type":"user","uuid":"u\#($0.offset)","message":{"role":"user","content":"\#($0.element)"}}"#)
            }
            let before = StoreGuideGateSeams.origin(in: Array(records.prefix(1)), agent: .claude)
            XCTAssertNotNil(before.person)
            XCTAssertEqual(StoreGuideGateSeams.origin(in: records, agent: .claude), before)
        }
    }

    /// Without `wait` the CLI leaves at once, so its going says nothing: the card stays for the person.
    func testWithoutWaitTheCardOutlivesTheCLIButNotTheTab() async throws {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        let tab = store.newSession(in: shop.root)
        store.newSession(in: shop.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        let asking = await connect(path, caller: ControlEnvironment.token(for: tab.id, secret: harness.service.controlSecret))
        let card = asking.send(.guideConfirmBrief(project: shop.root.path, wait: false))
        await until("answered at once") { asking.replies[card] != nil }
        XCTAssertEqual(asking.replies[card], .ack(cid: card))
        await until("the card is up") { store.briefConfirms.pending != nil }
        asking.close()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(store.briefConfirms.pending)

        store.closeSession(tab.id)
        await until("the tab that asked took the card with it") { store.briefConfirms.pending == nil }
    }

    func testClosingTheTabAnswersAWaitingCLI() async throws {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        let tab = store.newSession(in: shop.root), sibling = store.newSession(in: shop.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        let secret = harness.service.controlSecret
        let asking = await connect(path, caller: ControlEnvironment.token(for: tab.id, secret: secret))
        defer { asking.close() }
        let card = asking.send(.guideConfirmBrief(project: shop.root.path, wait: true))
        await until("the card is up") { store.briefConfirms.pending != nil }
        store.closeSession(sibling.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(store.briefConfirms.pending, "another tab's closing is not the asker's")
        store.closeSession(tab.id)
        await until("answered") { asking.replies[card] != nil }
        guard case .err(_, "withdrawn", _)? = asking.replies[card] else { return XCTFail("\(String(describing: asking.replies[card]))") }
        XCTAssertNil(store.briefConfirms.pending)
    }

    /// An OpenCode server's commands carry no tab, so any tab of the project may have asked.
    func testARequestWithNoTabGoesWithItsProjectsLastTab() async throws {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        let one = store.newSession(in: shop.root), two = store.newSession(in: shop.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        let asking = await connect(path)
        defer { asking.close() }
        _ = asking.send(.guideConfirmBrief(project: shop.root.path, wait: true))
        await until("the card is up") { store.briefConfirms.pending != nil }
        store.closeSession(one.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(store.briefConfirms.pending)
        store.closeSession(two.id)
        await until("withdrawn") { store.briefConfirms.pending == nil }
    }

    func testRefusalsAreOneSentenceAndPutUpNoCard() async throws {
        let empty = try project("empty", brief: nil), plain = try project("plain")
        let store = store(guided: [empty.root.path])
        store.newSession(in: empty.root)
        store.newSession(in: plain.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        let asking = await connect(path)
        defer { asking.close() }
        for (folder, expected) in [(empty.root, "no_brief"), (plain.root, "not_guided"), (temp!, "unknown_project")] {
            let cid = asking.send(.guideConfirmBrief(project: folder.path, wait: true))
            await until("answered") { asking.replies[cid] != nil }
            guard case .err(_, let code, let message?)? = asking.replies[cid] else { return XCTFail("\(String(describing: asking.replies[cid]))") }
            XCTAssertEqual(code, expected)
            XCTAssertEqual(message.filter { $0 == "." }.count, 1 + folder.path.filter { $0 == "." }.count, message)
        }
        XCTAssertNil(store.briefConfirms.pending)
    }

    /// More than a person reads on a card is more than they would be agreeing to.
    func testABriefTooLongForTheCardIsRefusedWithAnInstruction() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        let asking = await connect(served.path, caller: served.caller)
        defer { asking.close() }
        try write(String(repeating: "a", count: 32 * 1024 + 1), to: served.shop)
        for wait in [true, false] {
            let cid = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: wait))
            await until("answered") { asking.replies[cid] != nil }
            XCTAssertEqual(asking.replies[cid], .err(cid: cid, code: "brief_too_long",
                                                     message: "The direction brief is longer than 32 KB. Shorten it, then ask again."))
        }
        XCTAssertNil(served.store.briefConfirms.pending)
        try Data([0x66, 0xFF, 0xFE]).write(to: served.shop.briefURL)
        let cid = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
        await until("answered") { asking.replies[cid] != nil }
        XCTAssertEqual(asking.replies[cid], .err(cid: cid, code: "brief_not_text",
                                                 message: "The direction brief is not UTF-8 text. Write it again, then ask again."))

        try write(String(repeating: "a", count: 32 * 1024), to: served.shop)
        _ = asking.send(.guideConfirmBrief(project: served.shop.root.path, wait: true))
        await until("the card is up") { served.store.briefConfirms.pending != nil }
    }

    /// The card is put in front of the Mac's user, who a paired phone is not.
    func testAPairedPhoneCannotPutUpACard() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        let port = try await served.harness.start()
        let phone = FleetClient(key: served.harness.key)
        defer { phone.disconnect() }
        var cid: Int?, reply: ServerFrame?
        phone.onFrame = { frame in
            if case .snapshot = frame { cid = phone.send(.guideConfirmBrief(project: served.shop.root.path, wait: true)) }
            if let cid, frame.correlationID == cid { reply = frame }
        }
        phone.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await until("answered") { reply != nil }
        guard case .err(_, "out_of_scope", _)? = reply else { return XCTFail("\(String(describing: reply))") }
        XCTAssertNil(served.store.briefConfirms.pending)
    }

    // MARK: The CLI

    private func cli(_ arguments: String..., reply: (Int) -> ServerFrame) throws -> (code: Int32?, out: [String], err: [String], sent: FleetRequest?) {
        var out: [String] = [], err: [String] = [], code: Int32?, sent: FleetRequest?
        let transport = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(["guide", "confirm-brief"] + arguments), transport: transport,
                               context: CLIContext(selfID: nil, cwd: "/work/shop", json: false, isTTY: false),
                               out: { out.append($0) }, err: { err.append($0) }, finish: { code = $0 }, schedule: { _, _ in })
        runner.run()
        transport.push(.snapshot(seq: 1, fleet: .empty, reason: .initial))
        if case .req(let cid, let request)? = transport.sent.last {
            sent = request
            XCTAssertNil(code, "it waits for the answer")
            transport.push(reply(cid))
        }
        return (code, out, err, sent)
    }

    func testTheCLIExitsWithThePersonsAnswer() throws {
        let yes = try cli("--project", "/p", "--wait") { .briefConfirmed(cid: $0, confirmed: true) }
        XCTAssertEqual(yes.sent, .guideConfirmBrief(project: "/p", wait: true))
        XCTAssertEqual(yes.code, 0)
        XCTAssertEqual(yes.err, [])
        let no = try cli("--project", ".", "--wait") { .briefConfirmed(cid: $0, confirmed: false) }
        XCTAssertEqual(no.sent, .guideConfirmBrief(project: "/work/shop", wait: true), "the app's folder is not the caller's")
        XCTAssertEqual(no.code, 1)
        let none = try cli("--project", "/p", "--wait") { .err(cid: $0, code: "no_brief", message: "No brief.") }
        XCTAssertEqual(none.code, 3)
        XCTAssertEqual(none.err, ["flightdeck: No brief."])
        let shown = try cli("--project", "/p") { .ack(cid: $0) }
        XCTAssertEqual(shown.sent, .guideConfirmBrief(project: "/p", wait: false))
        XCTAssertEqual(shown.code, 0)
    }

    /// Printed when the wait begins, since a command cut off by a time limit prints nothing at its end.
    func testTheCLISaysItIsSafeToStopWaiting() throws {
        for (tellsTab, promise) in [(true, "Flight Deck will tell the agent their answer."),
                                    (false, "the card stays up, and running this again waits for the same answer.")] {
            var err: [String] = [], out: [String] = [], code: Int32?
            let transport = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(["guide", "confirm-brief", "--project", "/p", "--wait"]), transport: transport,
                                   context: CLIContext(selfID: nil, cwd: "/", json: false, isTTY: false),
                                   out: { out.append($0) }, err: { err.append($0) }, finish: { code = $0 }, schedule: { _, _ in })
            runner.run()
            transport.push(.snapshot(seq: 1, fleet: .empty, reason: .initial))
            guard case .req(let cid, _)? = transport.sent.last else { return XCTFail("\(transport.sent)") }
            transport.push(.briefWaiting(cid: cid, tellsTab: tellsTab))
            XCTAssertNil(code)
            XCTAssertEqual(out, [])
            XCTAssertEqual(err, ["flightdeck: waiting for the person to confirm the direction. It is safe to stop waiting: \(promise)"])
            transport.push(.briefConfirmed(cid: cid, confirmed: true))
            XCTAssertEqual(code, 0)
        }
    }

    /// `guide-start` reads 1 as "the person chose to keep editing", so nothing else may exit 1.
    func testARefusedProjectIsTwoWithASentence() throws {
        for (code, message) in [("unknown_project", "/p is not open."), ("not_guided", "/p is not guided."),
                                ("brief_too_long", "Too long."), ("brief_not_text", "Not text."), ("out_of_scope", nil)] as [(String, String?)] {
            let refused = try cli("--project", "/p", "--wait") { .err(cid: $0, code: code, message: message) }
            XCTAssertEqual(refused.code, 2, code)
            XCTAssertEqual(refused.out, [], code)
            XCTAssertEqual(refused.err.count, 1, code)
            XCTAssertTrue(refused.err[0].hasPrefix("flightdeck: ") && refused.err[0].hasSuffix("."), refused.err[0])
            if let message { XCTAssertEqual(refused.err, ["flightdeck: \(message)"]) }
        }
    }

    func testAnyOtherFailureIsSixtyNine() throws {
        for code in ["withdrawn", "stopped", "unsupported", "unhandled", "anything_new"] {
            let failed = try cli("--project", "/p", "--wait") { .err(cid: $0, code: code) }
            XCTAssertEqual(failed.code, 69, code)
            XCTAssertEqual(failed.err, ["flightdeck: \(code)"])
        }
        let stray = try cli("--project", "/p", "--wait") { .infraDone(cid: $0) }
        XCTAssertEqual(stray.code, 69)
    }

    func testLosingTheAppIsSixtyNineAtAnyPoint() throws {
        func run(_ lose: (FakeTransport) -> Void) throws -> (Int32?, [String]) {
            var code: Int32?, err: [String] = []
            let transport = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(["guide", "confirm-brief", "--project", "/p", "--wait"]), transport: transport,
                                   context: CLIContext(selfID: nil, cwd: "/", json: false, isTTY: false),
                                   out: { _ in }, err: { err.append($0) }, finish: { code = $0 }, schedule: { _, _ in })
            runner.run()
            lose(transport)
            return (code, err)
        }
        let absent = try run { $0.onDisconnect?(nil) }
        XCTAssertEqual(absent.0, 69)
        let quit = try run {
            $0.push(.snapshot(seq: 1, fleet: .empty, reason: .initial))
            $0.onDisconnect?(nil)
        }
        XCTAssertEqual(quit.0, 69)
        XCTAssertEqual(quit.1, ["flightdeck: Flight Deck quit before the brief was confirmed."])
        // The agent's sandbox refusing the socket is 77 for every other verb.
        let sandboxed = try run { $0.onDisconnect?(POSIXError(.EPERM)) }
        XCTAssertEqual(sandboxed.0, 69)
        XCTAssertEqual(sandboxed.1, ["flightdeck: the agent's sandbox blocked Flight Deck's control socket."])
    }

    // MARK: The built tools

    private func fdGuideBinary() throws -> URL {
        var app = Bundle(for: type(of: self)).bundleURL
        while app.pathExtension != "app" {
            guard app.path != "/" else { throw XCTSkip("test bundle is not inside a built app") }
            app = app.deletingLastPathComponent()
        }
        return app.appendingPathComponent("Contents/MacOS/fd-guide")
    }

    /// `fd-guide brief request-confirm` as an agent on a shared server runs it: the built binary, with
    /// no `FLIGHTDECK_CLI`, over a real socket.
    private func fdGuide(in folder: URL, socket: String, environment: [String: String] = [:], binary: URL? = nil) throws -> Task<(code: Int32, out: String, err: String), Error> {
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = try binary ?? fdGuideBinary()
        process.arguments = ["brief", "request-confirm"]
        process.currentDirectoryURL = folder
        process.environment = ["PATH": "/usr/bin:/bin", "FLIGHT_DECK_CONTROL_SOCKET": socket].merging(environment) { $1 }
        process.standardOutput = out; process.standardError = err
        try process.run()
        return Task.detached {
            let outData = out.fileHandleForReading.readDataToEndOfFile(), errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
        }
    }

    func testFDGuideExitsWithWhatHappened() async throws {
        let shop = try project("shop"), plain = try project("plain"), empty = try project("empty", brief: nil)
        let store = store(guided: [shop.root.path, empty.root.path])
        let tab = store.newSession(in: shop.root)
        store.newSession(in: plain.root)
        store.newSession(in: empty.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        func card() async { await until("the card is up") { store.briefConfirms.pending != nil } }

        let keep = try fdGuide(in: shop.root, socket: path)
        await card()
        try respond(store.briefConfirms, false)
        let kept = try await keep.value
        XCTAssertEqual(kept.code, 1, kept.err)

        let notGuided = try await fdGuide(in: plain.root, socket: path).value
        XCTAssertEqual(notGuided.code, 2)
        XCTAssertEqual(notGuided.err, "flightdeck: \(plain.root.path) is not a guided project.\n")
        let noBrief = try await fdGuide(in: empty.root, socket: path).value
        XCTAssertEqual(noBrief.code, 3, noBrief.err)

        let killer = temp.appendingPathComponent("flightdeck")
        try Data("#!/bin/sh\nkill -HUP $$\n".utf8).write(to: killer)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: killer.path)
        let killed = try await fdGuide(in: shop.root, socket: path, environment: ["FLIGHTDECK_CLI": killer.path]).value
        XCTAssertEqual(killed.code, 69, "killed by a signal")
        // No `flightdeck` beside it or on PATH, and one that is there but cannot be run.
        let bundled = try fdGuideBinary(), alone = temp.appendingPathComponent("alone/fd-guide")
        try FileManager.default.createDirectory(at: alone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundled, to: alone)
        let missing = try await fdGuide(in: shop.root, socket: path, binary: alone).value
        XCTAssertEqual(missing.code, 69, missing.err)
        XCTAssertTrue(missing.err.contains("cannot find flightdeck"), missing.err)
        let broken = alone.deletingLastPathComponent().appendingPathComponent("flightdeck")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0]).write(to: broken)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
        let unrunnable = try await fdGuide(in: shop.root, socket: path, binary: alone).value
        XCTAssertEqual(unrunnable.code, 69, unrunnable.err)
        XCTAssertTrue(unrunnable.err.contains("cannot run"), unrunnable.err)
        let absent = try await fdGuide(in: shop.root, socket: "/tmp/fdbrief-nobody-home.sock").value
        XCTAssertEqual(absent.code, 69, absent.err)
        XCTAssertTrue(absent.err.contains("cannot reach Flight Deck"), absent.err)

        let yes = try fdGuide(in: shop.root, socket: path)
        await card()
        try respond(store.briefConfirms, true)
        let confirmed = try await yes.value
        XCTAssertEqual(confirmed.code, 0, confirmed.err)

        try write("another direction", to: shop)
        let closing = try fdGuide(in: shop.root, socket: path,
                                  environment: ["FLIGHT_DECK_CALLER": ControlEnvironment.token(for: tab.id, secret: harness.service.controlSecret)])
        await card()
        store.closeSession(tab.id)
        let withdrawn = try await closing.value
        XCTAssertEqual(withdrawn.code, 69)
        XCTAssertEqual(withdrawn.err, """
            flightdeck: waiting for the person to confirm the direction. It is safe to stop waiting: Flight Deck will tell the agent their answer.
            flightdeck: The request was withdrawn: the tab that asked was closed, or the project is no longer guided.

            """, "the app was reached, so nothing says it was not")
    }

    /// An agent's time limit may kill `fd-guide` alone. A `flightdeck` left behind would still count as
    /// someone waiting, and the answer would reach nobody.
    func testKillingFDGuideStopsTheWait() async throws {
        let served = try await serve()
        defer { served.harness.service.stop() }
        let process = Process()
        process.executableURL = try fdGuideBinary()
        process.arguments = ["brief", "request-confirm"]
        process.currentDirectoryURL = served.shop.root
        process.environment = ["PATH": "/usr/bin:/bin", "FLIGHT_DECK_CONTROL_SOCKET": served.path, "FLIGHT_DECK_CALLER": served.caller]
        process.standardError = FileHandle.nullDevice
        try process.run()
        await until("the card is up") { served.store.briefConfirms.pending != nil }
        kill(process.processIdentifier, SIGKILL)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNotNil(served.store.briefConfirms.pending)
        try respond(served.store.briefConfirms, true)
        XCTAssertEqual(spy.sent, [Self.confirmedLine])
    }

    func testFDGuideSaysSixtyNineWhenTheAppQuits() async throws {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        store.newSession(in: shop.root)
        let (harness, path) = try await standUp(store)
        let asking = try fdGuide(in: shop.root, socket: path)
        await until("the card is up") { store.briefConfirms.pending != nil }
        harness.service.stop()
        let quit = try await asking.value
        XCTAssertEqual(quit.code, 69)
        XCTAssertEqual(quit.err, """
            flightdeck: waiting for the person to confirm the direction. It is safe to stop waiting: the card stays up, and running this again waits for the same answer.
            flightdeck: Flight Deck quit before the brief was confirmed.

            """)
    }
}
