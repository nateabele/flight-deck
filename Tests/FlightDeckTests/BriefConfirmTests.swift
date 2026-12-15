import FleetKit
import GuideKit
import XCTest
@testable import FlightDeck

/// The card that confirms the direction brief for an agent with no plan approval: the queue behind
/// it, which project a request may name, and the request over the real control socket.
@MainActor
final class BriefConfirmTests: XCTestCase {
    private var temp: URL!
    private var sockets: [String] = []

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

    private func write(_ brief: String, to project: GuideProject) throws { try Data(brief.utf8).write(to: project.briefURL) }

    private func wroteNothing(_ project: GuideProject) -> Bool {
        !FileManager.default.fileExists(atPath: project.confirmationURL.path)
    }

    private func ask(_ queue: BriefConfirmQueue, _ project: GuideProject, askers: Set<UUID> = []) -> Task<Bool, Error> {
        Task { try await queue.request(project: project.root, askers: askers) }
    }

    private func until(_ what: String, _ holds: () -> Bool) async {
        for _ in 0..<2000 where !holds() { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(holds(), what)
    }

    // MARK: The queue

    func testConfirmingWritesACardConfirmation() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let answer = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        XCTAssertEqual(queue.pending?.project.path, shop.root.path)
        XCTAssertEqual(queue.pending?.markdown, "# Direction\n\nA shop for cards.\n")
        queue.resolve(confirmed: true)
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
        queue.resolve(confirmed: false)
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
        queue.resolve(confirmed: false)
        let a = try await one.value
        XCTAssertFalse(a)
        XCTAssertEqual(queue.pending?.project.path, second.root.path, "the next card follows the answer")
        XCTAssertEqual(queue.pending?.markdown, "two")
        queue.resolve(confirmed: true)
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
        queue.resolve(confirmed: true)
        XCTAssertTrue(wroteNothing(shop), "the new text was never read")
        XCTAssertEqual(queue.pending?.id, shown.id, "the same card, not a second one")
        XCTAssertEqual(queue.pending?.markdown, "500 a month")
        XCTAssertNotNil(queue.pending?.notice, "the person is told why the card is still up")
        queue.resolve(confirmed: true)
        let confirmed = try await answer.value
        XCTAssertTrue(confirmed)
        XCTAssertTrue(Brief.state(in: shop).isConfirmed)
    }

    func testABriefDeletedUnderTheCardIsNoBrief() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop")
        let answer = ask(queue, shop)
        await until("the card is up") { queue.pending != nil }
        try FileManager.default.removeItem(at: shop.briefURL)
        queue.resolve(confirmed: true)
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

    func testACancelledRequestIsWithdrawnShownOrWaiting() async throws {
        let queue = BriefConfirmQueue(), first = try project("first"), second = try project("second"), third = try project("third")
        let one = ask(queue, first)
        await until("the first card is up") { queue.pending != nil }
        let two = ask(queue, second), three = ask(queue, third)
        for _ in 0..<20 { await Task.yield() }
        two.cancel()
        let skipped = await two.result
        XCTAssertThrowsError(try skipped.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(queue.pending?.project.path, first.root.path, "the card being read stays up")
        one.cancel()
        _ = await one.result
        XCTAssertEqual(queue.pending?.project.path, third.root.path)
        three.cancel()
        _ = await three.result
        XCTAssertNil(queue.pending)
    }

    // MARK: The text

    /// Nothing in the file may be missing from the card: markdown hides where a link goes.
    func testTheCardShowsEverythingTheBriefSays() {
        let shown = String(BriefText.rendered("# Cost\r\n\n**Free** to [start](https://example.com/500-a-month) <!-- then paid -->\n- https://a.b\n![logo](c.png)").characters)
        XCTAssertEqual(shown, "Cost\n\nFree to start (https://example.com/500-a-month) <!-- then paid -->\n- https://a.b\nlogo (c.png)")
    }

    // MARK: Which project

    private func store(guided: Set<String>) -> SessionStore {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.storedProjectSettings = Dictionary(uniqueKeysWithValues: guided.map { ($0, ProjectSettings(guided: true)) })
        return SessionStore(provider: nil, persistence: nil, preferences: preferences)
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

    /// An agent working in a worktree with its own brief is gated by that one, so that is the one it confirms.
    func testATabsWorktreeWithItsOwnBriefBelongsToItsProject() throws {
        let shop = try project("shop"), worktree = try project("elsewhere/shop-login")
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
    }

    // MARK: Over the real control socket

    /// One local connection, kept open, whose replies a test awaits by the `cid` it sent.
    private final class Connection {
        private let client: FleetClient
        private(set) var replies: [Int: ServerFrame] = [:]
        private(set) var ready = false

        init(to path: String, caller: String? = nil) {
            client = FleetClient(localCaller: caller)
            client.onFrame = { [weak self] frame in
                if case .snapshot = frame { self?.ready = true }
                if let cid = frame.correlationID { self?.replies[cid] = frame }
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

        store.briefConfirms.resolve(confirmed: true)
        await until("answered") { asking.replies[card] != nil }
        XCTAssertEqual(asking.replies[card], .briefConfirmed(cid: card, confirmed: true))
        XCTAssertTrue(Brief.state(in: shop).isConfirmed)
    }

    func testAWaitingCLIThatGoesAwayTakesItsCardWithIt() async throws {
        let shop = try project("shop"), store = store(guided: [shop.root.path])
        store.newSession(in: shop.root)
        let (harness, path) = try await standUp(store)
        defer { harness.service.stop() }
        let asking = await connect(path)
        _ = asking.send(.guideConfirmBrief(project: shop.root.path, wait: true))
        await until("the card is up") { store.briefConfirms.pending != nil }
        asking.close()
        await until("the card is gone") { store.briefConfirms.pending == nil }
        XCTAssertTrue(wroteNothing(shop))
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

    /// `guide-start` reads 1 as "the person chose to keep editing", so nothing else may exit 1.
    func testARefusedProjectIsTwoWithASentence() throws {
        for (code, message) in [("unknown_project", "/p is not open."), ("not_guided", "/p is not guided."), ("out_of_scope", nil)] as [(String, String?)] {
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
        store.briefConfirms.resolve(confirmed: false)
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
        store.briefConfirms.resolve(confirmed: true)
        let confirmed = try await yes.value
        XCTAssertEqual(confirmed.code, 0, confirmed.err)

        try write("another direction", to: shop)
        let closing = try fdGuide(in: shop.root, socket: path,
                                  environment: ["FLIGHT_DECK_CALLER": ControlEnvironment.token(for: tab.id, secret: harness.service.controlSecret)])
        await card()
        store.closeSession(tab.id)
        let withdrawn = try await closing.value
        XCTAssertEqual(withdrawn.code, 69)
        XCTAssertEqual(withdrawn.err, "flightdeck: The tab that asked was closed before the brief was confirmed.\n",
                       "the app was reached, so nothing says it was not")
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
        XCTAssertEqual(quit.err, "flightdeck: Flight Deck quit before the brief was confirmed.\n")
    }
}
