import FleetKit
import SwiftUI
import GuideKit
import SwiftUI
import Network
import XCTest
@testable import FlightDeck

/// The stage through the real store, the real services and the real control socket: which tabs have one,
/// who may change it, and the button that stands in for the brief card.
@MainActor
final class GuideStageWiringTests: XCTestCase {
    private var temp: URL!
    private var sockets: [String] = []
    private var harnesses: [FleetTestHarness] = []
    private let spy = SpyInjector()
    private let preferences = PreferencesStore(persistence: nil)

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("stage wiring \(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        preferences.guideMode = .guided
        spy.viewportOverride = Self.composer("")
    }

    override func tearDown() async throws {
        harnesses.forEach { $0.service.stop() }
        harnesses = []
        sockets.forEach { unlink($0) }
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: Fixture

    private static let rule = String(repeating: "─", count: 60)
    private static func composer(_ text: String) -> String { "⏺ Hello.\n\n\(rule)\n❯ \(text)\n\(rule)\n  ? for shortcuts\n" }

    private func project(_ name: String, brief: String? = nil) throws -> GuideProject {
        let project = GuideProject(root: temp.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        if let brief { try write(brief, to: project) }
        return project
    }

    private func write(_ text: String, to project: GuideProject) throws { try Data(text.utf8).write(to: project.briefURL, options: .atomic) }
    private func digest(_ text: String) -> String { Brief.digest(of: Data(text.utf8)) }

    private func makeStore() -> SessionStore {
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        store.installHomeGuideSkills = { _, _ in true }   // never the real agent homes
        store.transcriptsRootOverride = temp.appendingPathComponent("transcripts")
        store.answerAbortSink = { _ in }
        store.injectionSettle = { $0() }
        store.injectorOverride = spy
        store.guideStages.defaults = nil
        harnesses.append(FleetTestHarness(store: store))
        return store
    }

    private func be(_ activity: SessionActivity, _ tab: UUID, in store: SessionStore) {
        store.applyRegistryForTesting([tab: SessionStatus(activity: activity)])
        store.maintenanceTickForTesting()
    }

    private func until(_ what: String, seconds: TimeInterval = 5, _ holds: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !holds(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(holds(), what)
    }

    private func read(_ stage: GuideStage) async throws {
        let reading = try XCTUnwrap(stage.reading)
        reading.appeared()
        reading.reachedEnd(of: reading.shown.digest)
        await until("it may be approved") { reading.canConfirm }
    }

    private let regulars = GuideKey(label: "My regulars", says: "My regulars. They already know us.")

    // MARK: Who has one

    func testOnlyAGuidedTabOfAPersonWhoDoesNotCodeHasAStage() throws {
        let store = makeStore(), shop = try project("shop").root
        let tab = store.newSession(in: shop).id, worker = store.newSession(in: shop, swarmAgent: true).id
        XCTAssertNotNil(store.guideStages.byTab[tab], "there before the first beat")
        XCTAssertNil(store.guideStages.byTab[worker])
        let own = try project("own code").root
        preferences.setProjectSettings(own.path, ProjectSettings(guided: false))
        XCTAssertNil(store.guideStages.byTab[store.newSession(in: own).id])

        preferences.setProjectSettings(shop.path, ProjectSettings(guided: false))
        store.maintenanceTickForTesting()
        XCTAssertNil(store.guideStages.byTab[tab])
        preferences.setProjectSettings(shop.path, ProjectSettings(guided: true))
        store.maintenanceTickForTesting()
        XCTAssertNotNil(store.guideStages.byTab[tab])

        preferences.guideMode = .developer   // whatever the project says
        store.maintenanceTickForTesting()
        XCTAssertEqual(store.guideStages.byTab.count, 0)
        preferences.guideMode = .guidedExplain
        store.maintenanceTickForTesting()
        store.closeSession(tab)
        XCTAssertNil(store.guideStages.byTab[tab])
    }

    func testTheChoiceToHideItIsRemembered() throws {
        let suite = "GuideStageWiringTests-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(GuideStages(defaults: defaults).isShown)
        GuideStages(defaults: defaults).isShown = false
        XCTAssertFalse(GuideStages(defaults: defaults).isShown)
        let store = makeStore(), tab = store.newSession(in: try project("shop").root).id
        XCTAssertNotNil(store.guideStages.visible(for: tab))
        XCTAssertNil(store.guideStages.hidden(for: tab))
        store.guideStages.isShown = false
        XCTAssertNil(store.guideStages.visible(for: tab))
        XCTAssertNotNil(store.guideStages.hidden(for: tab), "what the handle at the window's edge brings back")
        XCTAssertNil(store.guideStages.hidden(for: UUID()), "a tab without a stage has no handle")
    }

    func testTheWidthOfThePanelIsRemembered() throws {
        let suite = "GuideStageWiringTests-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(GuideStages(defaults: defaults).width)
        GuideStages(defaults: defaults).width = 612
        XCTAssertEqual(GuideStages(defaults: defaults).width, 612)
        GuideStages(defaults: defaults).width = nil
        XCTAssertNil(GuideStages(defaults: defaults).width, "a double-click goes back to the usual")
    }

    private final class Grid: NSView {
        var widths: [CGFloat] = []
        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            if size.width > 0, widths.last != size.width { widths.append(size.width) }
        }
    }
    private struct GridView: NSViewRepresentable {
        let grid: Grid
        func makeNSView(context: Context) -> Grid { grid }
        func updateNSView(_ view: Grid, context: Context) {}
    }

    /// The stage slides; the terminal must not, since each of its sizes reflows the whole grid.
    func testHidingAndShowingSlidesTheStageAndResizesTheTerminalOnce() throws {
        let store = makeStore(), tab = store.newSession(in: try project("shop").root).id, grid = Grid()
        let host = StageHost(stages: store.guideStages, tab: tab, agent: "Claude", fontSize: { nil }, usualFontSize: 13, surface: nil,
                             browsers: StageBrowsers()) { GridView(grid: grid) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: host.frame(width: 1400, height: 760))
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        wait(0.5)
        let beside = try XCTUnwrap(grid.widths.last)
        XCTAssertLessThan(beside, 1400 - StageHandle.width)
        grid.widths = []
        store.guideStages.isShown = false
        wait(StageHandle.slide + 0.5)
        XCTAssertEqual(grid.widths, [1400 - StageHandle.width])
        grid.widths = []
        store.guideStages.isShown = true
        wait(StageHandle.slide + 0.5)
        XCTAssertEqual(grid.widths, [beside])
        // Changed their mind halfway.
        store.guideStages.isShown = false
        wait(StageHandle.slide / 3)
        store.guideStages.isShown = true
        wait(StageHandle.slide + 0.5)
        XCTAssertEqual(grid.widths.last, beside)
    }

    // MARK: A key, from the skill to the terminal

    func testAKeyIsTypedIntoItsTabAndSent() async throws {
        let store = makeStore(), tab = store.newSession(in: try project("shop").root).id
        let stage = try XCTUnwrap(store.guideStages.byTab[tab])
        be(.busy, tab, in: store)
        XCTAssertTrue(store.guideStages.apply(.keys([regulars]), to: tab))
        be(.idle, tab, in: store)
        XCTAssertEqual(stage.keys, [regulars])
        await until("settled") { !stage.isSettling }
        spy.events = []

        spy.viewportOverride = Self.composer("Only reg")
        stage.press(regulars)
        XCTAssertEqual(spy.events, [], "the person is writing")
        XCTAssertEqual(stage.turn, .typing)
        spy.viewportOverride = Self.composer("Try \"fix lint errors\"")   // claude's own hint
        store.maintenanceTickForTesting()
        store.maintenanceTickForTesting()
        XCTAssertEqual(stage.turn, .theirs)
        stage.press(regulars)
        XCTAssertEqual(spy.sent, [regulars.says])
        XCTAssertEqual(stage.saying, regulars.says)
        XCTAssertEqual(stage.keys, [])
    }

    func testAMessageFromAnywhereElseTakesTheKeysAway() async throws {
        let store = makeStore(), tab = store.newSession(in: try project("shop").root).id
        let stage = try XCTUnwrap(store.guideStages.byTab[tab])
        be(.busy, tab, in: store)
        _ = store.guideStages.apply(.keys([regulars]), to: tab)
        be(.idle, tab, in: store)
        XCTAssertEqual(stage.keys, [regulars])
        _ = store.submitPrompt("From the phone", token: UUID(), to: tab)
        XCTAssertEqual(stage.keys, [])
    }

    /// A new tab where a plan was begun in another: claude opens with nothing to say, so the plan is there
    /// and the keys are the way on. An empty stage would leave the person at an empty prompt.
    func testANewTabOnADraftOffersAWayOn() async throws {
        let store = makeStore(), shop = try project("shop", brief: "# Saturday Bread\n\n## What it is\nA page.\n")
        let tab = store.newSession(in: shop.root).id, stage = try XCTUnwrap(store.guideStages.byTab[tab])
        be(.idle, tab, in: store)
        await until("the keys") { !stage.keys.isEmpty }
        XCTAssertEqual(stage.keys, StageRules.standardKeys(afterQuestion: false))
        XCTAssertEqual(stage.turn, .theirs)
        XCTAssertEqual(stage.name, "Saturday Bread")
        XCTAssertEqual(stage.plan[0].text, "A page.")
        XCTAssertEqual(stage.approval, .notReady)
        await until("settled") { !stage.isSettling }
        stage.press(try XCTUnwrap(stage.keys.first))
        XCTAssertEqual(spy.sent, ["What’s next?"])
    }

    /// Claude's setup, shown before it reports any status at all.
    func testClaudesSetupScreenIsItsTurnToAsk() throws {
        let store = makeStore(), tab = store.newSession(in: try project("shop").root).id
        spy.viewportOverride = try TimelineFixtureTests.text("login-theme-picker.captured", in: "Claude")
        store.maintenanceTickForTesting()
        XCTAssertEqual(store.guideStages.byTab[tab]?.turn, .dialog)
        XCTAssertEqual(store.guideStages.byTab[tab]?.keys, [])
    }

    // MARK: Who may change it

    func testScope() {
        let request = FleetRequest.guideStage(change: "{}"), me = UUID()
        XCTAssertTrue(ControlScope.permits(request, level: .full, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(request, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(request, level: .readOnly, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(request, level: .ownSession, caller: .invalid))
        for level in ControlScopeLevel.allCases { XCTAssertFalse(ControlScope.permits(request, level: level, caller: .intakeRunner(UUID()))) }
    }

    func testTheRequestRoundTrips() throws {
        let request = FleetRequest.guideStage(change: StageRules.text(.keys([regulars])))
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: data), request)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""op":"guide.stage""#))
    }

    private final class Connection {
        let client: FleetClient
        private(set) var replies: [Int: ServerFrame] = [:]
        private(set) var ready = false

        init(_ client: FleetClient) {
            self.client = client
            client.onFrame = { [weak self] frame in
                if case .snapshot = frame { self?.ready = true }
                if let cid = frame.correlationID { self?.replies[cid] = frame }
            }
        }
    }

    private func serve(_ store: SessionStore) async throws -> (String, FleetTestHarness) {
        let path = "/tmp/fdstage-\(UUID().uuidString.prefix(8)).sock", harness = try XCTUnwrap(harnesses.last)
        sockets.append(path)
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        return (path, harness)
    }

    private func send(_ change: String, over client: FleetClient, connect: (FleetClient) -> Void) async -> ServerFrame? {
        let connection = Connection(client)
        connect(client)
        await until("connected") { connection.ready }
        let cid = client.send(.guideStage(change: change))
        await until("answered") { connection.replies[cid] != nil }
        client.disconnect()
        return connection.replies[cid]
    }

    private func code(_ frame: ServerFrame?) -> String? {
        switch frame {
        case .ack: "ack"
        case .err(_, let code, _): code
        default: nil
        }
    }

    func testOnlyTheTabItselfChangesItsStage() async throws {
        let store = makeStore(), shop = try project("shop").root
        let tab = store.newSession(in: shop).id, other = store.newSession(in: shop).id, worker = store.newSession(in: shop, swarmAgent: true).id
        let (path, harness) = try await serve(store)
        let building = StageRules.text(.building("Adding your prices"))
        func ask(_ caller: UUID?, _ change: String) async -> ServerFrame? {
            let token = caller.map { ControlEnvironment.token(for: $0, secret: harness.service.controlSecret) }
            return await send(change, over: FleetClient(localCaller: token)) { $0.connect(toLocal: path, lastSeq: 0) }
        }
        let done = await ask(tab, building)
        XCTAssertEqual(code(done), "ack")
        XCTAssertEqual(store.guideStages.byTab[tab]?.building, "Adding your prices")
        XCTAssertNil(store.guideStages.byTab[other]?.building)

        let refused = await ask(tab, StageRules.text(.keys([GuideKey(label: "Go", says: "/clear")])))
        guard case .err(_, "stage_refused", let why?)? = refused else { return XCTFail("\(String(describing: refused))") }
        XCTAssertTrue(why.hasSuffix("."), why)

        for nobody in [nil, worker, UUID()] as [UUID?] {
            let reply = await ask(nobody, building)
            XCTAssertEqual(code(reply), "no_stage")
        }
        store.guideStages.isShown = false
        let hidden = await ask(tab, building)
        XCTAssertEqual(code(hidden), "no_stage")

        store.guideStages.isShown = true
        let port = try await harness.start()
        let phone = await send(building, over: FleetClient(key: harness.key)) { $0.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0) }
        XCTAssertEqual(code(phone), "out_of_scope")
    }

    // MARK: The CLI, and the built tool

    private func cli(_ reply: (Int) -> ServerFrame) throws -> (Int32?, [String], FleetRequest?) {
        var err: [String] = [], code: Int32?, sent: FleetRequest?
        let transport = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(["guide", "stage", "{}"]), transport: transport,
                               context: CLIContext(selfID: nil, cwd: "/", json: false, isTTY: false),
                               out: { _ in }, err: { err.append($0) }, finish: { code = $0 }, schedule: { _, _ in })
        runner.run()
        transport.push(.snapshot(seq: 1, fleet: .empty, reason: .initial))
        if case .req(let cid, let request)? = transport.sent.last {
            sent = request
            transport.push(reply(cid))
        }
        return (code, err, sent)
    }

    func testTheCLIsExitCodes() throws {
        let done = try cli { .ack(cid: $0) }
        XCTAssertEqual(done.0, 0)
        XCTAssertEqual(done.1, [])
        XCTAssertEqual(done.2, .guideStage(change: "{}"))
        let refused = try cli { .err(cid: $0, code: "stage_refused", message: "Send at most 4 keys.") }
        XCTAssertEqual(refused.0, 2)
        XCTAssertEqual(refused.1, ["flightdeck: Send at most 4 keys."])
        for code in ["no_stage", "unsupported", "anything_new"] { XCTAssertEqual(try cli { .err(cid: $0, code: code) }.0, 69, code) }
        XCTAssertEqual(try cli { .err(cid: $0, code: "out_of_scope") }.0, 2)
        for bad in [["guide", "stage"], ["guide", "stage", "{}", "--bogus"]] { XCTAssertThrowsError(try CLIArguments.parse(bad)) }
    }

    func testLosingTheAppIsSixtyNine() throws {
        for error in [nil, POSIXError(.EPERM)] as [Error?] {
            var code: Int32?
            let transport = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(["guide", "stage", "{}"]), transport: transport,
                                   context: CLIContext(selfID: nil, cwd: "/", json: false, isTTY: false),
                                   out: { _ in }, err: { _ in }, finish: { code = $0 }, schedule: { _, _ in })
            runner.run()
            transport.onDisconnect?(error)
            XCTAssertEqual(code, 69)
        }
    }

    /// `fd-guide` as a tab runs it, through `flightdeck` and the socket.
    func testTheBuiltTool() async throws {
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let binary = app.appendingPathComponent("MacOS/fd-guide")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("the test bundle is not inside a built app") }
        let store = makeStore(), shop = try project("shop").root, tab = store.newSession(in: shop).id
        let (path, harness) = try await serve(store)
        be(.idle, tab, in: store)
        func run(_ arguments: String..., from caller: UUID? = nil) async throws -> (Int32, String) {
            let process = Process(), err = Pipe()
            (process.executableURL, process.arguments, process.currentDirectoryURL) = (binary, arguments, shop)
            process.environment = ["PATH": "/usr/bin:/bin", "FLIGHT_DECK_CONTROL_SOCKET": path,
                                   "FLIGHT_DECK_CALLER": ControlEnvironment.token(for: caller ?? tab, secret: harness.service.controlSecret)]
            (process.standardError, process.standardOutput) = (err, FileHandle.nullDevice)
            try process.run()
            return await Task.detached {
                let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                return (process.terminationStatus, text)
            }.value
        }
        let stage = try XCTUnwrap(store.guideStages.byTab[tab])
        let keys = try await run("keys", #"[{"label":"My regulars","says":"My regulars. They already know us."}]"#)
        XCTAssertEqual(keys.0, 0, keys.1)
        XCTAssertEqual(stage.keys, [regulars])
        let show = try await run("show", "http://localhost:3000")
        XCTAssertEqual(show.0, 0, show.1)
        XCTAssertEqual(stage.product?.absoluteString, "http://localhost:3000")
        let building = try await run("building", "Adding your prices")
        XCTAssertEqual(building.0, 0, building.1)
        XCTAssertEqual(stage.building, "Adding your prices")
        let clear = try await run("keys", "--clear")
        XCTAssertEqual(clear.0, 0, clear.1)
        let refused = try await run("show", "https://example.com")
        XCTAssertEqual(refused.0, 2)
        XCTAssertEqual(refused.1.split(separator: "\n").count, 1, refused.1)
        let nobody = try await run("building", "x", from: UUID())
        XCTAssertEqual(nobody.0, 69, nobody.1)
        XCTAssertEqual(nobody.1.split(separator: "\n").count, 1, nobody.1)
    }

    /// A turn's one command: the plan on disk, the keys on the stage, and not a word in the terminal. With
    /// `--ready` it goes on to wait, and ends as `brief request-confirm` does.
    func testTheBuiltToolTakesThePlanAndTheKeysAtOnce() async throws {
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let binary = app.appendingPathComponent("MacOS/fd-guide")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("the test bundle is not inside a built app") }
        let store = makeStore(), shop = GuideProject(root: temp.appendingPathComponent("shop", isDirectory: true))
        try FileManager.default.createDirectory(at: shop.root, withIntermediateDirectories: true)
        let tab = store.newSession(in: shop.root).id, stage = try XCTUnwrap(store.guideStages.byTab[tab])
        let (path, harness) = try await serve(store)
        be(.idle, tab, in: store)
        func start(_ arguments: [String], given text: String, caller: UUID? = nil) throws -> Task<(Int32, String), Never> {
            let process = Process(), input = Pipe(), output = Pipe()
            (process.executableURL, process.arguments, process.currentDirectoryURL) = (binary, arguments, shop.root)
            process.environment = ["PATH": "/usr/bin:/bin", "FLIGHT_DECK_CONTROL_SOCKET": path, "FD_GUIDED": "1", "FD_GUIDE_ROOT": shop.root.path,
                                   "FLIGHT_DECK_CALLER": ControlEnvironment.token(for: caller ?? tab, secret: harness.service.controlSecret)]
            (process.standardInput, process.standardError, process.standardOutput) = (input, output, output)
            try process.run()
            input.fileHandleForWriting.write(Data(text.utf8))
            try input.fileHandleForWriting.close()
            return Task.detached {
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                return (process.terminationStatus, text)
            }
        }
        let key = "---\nMy regulars | My regulars. They already know us.\n"
        let first = try await start(["plan", "Saturday Bread"], given: "## What it is\nA page.\n" + key).value
        XCTAssertEqual(first.0, 0)
        XCTAssertEqual(first.1, "", "it says nothing")
        XCTAssertEqual(stage.keys, [regulars])
        XCTAssertEqual(try String(contentsOf: shop.briefURL, encoding: .utf8), "# Saturday Bread\n\n## What it is\nA page.\n")
        stage.refresh()
        XCTAssertEqual(store.session(for: tab)?.title, "Saturday Bread", "the tab has the plan's name")

        let wrong = try await start(["plan", "Sunday Bread"], given: "## What it is\nAnother.\n---\nNo words\n").value
        XCTAssertEqual(wrong.0, 2)
        XCTAssertEqual(wrong.1.split(separator: "\n").count, 1, wrong.1)
        XCTAssertTrue(try String(contentsOf: shop.briefURL, encoding: .utf8).contains("A page."), "a refusal changes nothing")

        let elsewhere = try await start(["plan", "Saturday Bread"], given: "## What it is\nA page.\n" + key, caller: UUID()).value
        XCTAssertEqual(elsewhere.0, 0, "the plan is written, with or without a stage")
        XCTAssertEqual(elsewhere.1, "")

        let only = try await start(["keys"], given: "Anyone | Anyone nearby.\n").value
        XCTAssertEqual(only.0, 0, only.1)
        XCTAssertEqual(stage.keys.map(\.label), ["Anyone"])
        let none = try await start(["keys"], given: "").value
        XCTAssertEqual(none.0, 2, none.1)

        for approves in [false, true] {
            let ready = try start(["plan", "Saturday Bread", "--ready"], given: "## What it is\nA page, \(approves).\n" + key)
            await until("the person is asked") { stage.refresh(); return store.briefCards[tab] != nil && stage.plan[0].text == "A page, \(approves)." }
            if approves {
                try await read(stage)
                stage.approve(digest: try XCTUnwrap(stage.reading?.shown.digest))
            } else {
                store.guideStages.isShown = false
                store.briefConfirms.resolve(try XCTUnwrap(store.briefConfirms.pending), confirmed: false)
                store.guideStages.isShown = true
            }
            let answer = await ready.value
            XCTAssertEqual(answer.0, approves ? 0 : 1, answer.1)
        }
        XCTAssertTrue(Brief.state(in: shop).isConfirmed)
    }

    // MARK: The stage's button in the card's place

    private static let brief = "# Direction\n\nBread.\n"

    private func asking(_ store: SessionStore, _ project: GuideProject, _ tab: UUID) -> Task<Bool, Error> {
        Task { try await store.briefConfirms.request(project: project.root, tab: tab, askers: [tab]) }
    }

    func testTheRequestWaitsOnTheStagesButton() async throws {
        let store = makeStore(), shop = try project("shop", brief: Self.brief), tab = store.newSession(in: shop.root).id
        let stage = try XCTUnwrap(store.guideStages.byTab[tab])
        be(.busy, tab, in: store)
        XCTAssertEqual(stage.approval, .notReady, "not one of the five sections is there")
        let answer = asking(store, shop, tab)
        await until("the stage offers it") { stage.approval == .ready(digest: self.digest(Self.brief)) }
        XCTAssertNil(store.briefConfirms.pending, "no card over the stage")
        XCTAssertNotNil(store.briefCards[tab], "the sidebar still says that it waits for the person")
        try await read(stage)
        stage.approve(digest: digest(Self.brief))
        let confirmed = try await answer.value
        XCTAssertTrue(confirmed)
        XCTAssertEqual(stage.approval, .approved)
        guard case .confirmed(let confirmation) = Brief.state(in: shop) else { return XCTFail() }
        XCTAssertEqual(confirmation.via, "stage")
        XCTAssertEqual(store.promptQueue[tab] ?? [], [], "the command brings the answer")
        XCTAssertNil(store.briefCards[tab])
    }

    func testClosingTheStageBringsTheCardAndOpeningItTakesTheCardBack() async throws {
        let store = makeStore(), shop = try project("shop", brief: Self.brief), tab = store.newSession(in: shop.root).id
        let answer = asking(store, shop, tab)
        await until("asked") { store.briefCards[tab] != nil }
        XCTAssertNil(store.briefConfirms.pending)
        store.guideStages.isShown = false
        XCTAssertEqual(store.briefConfirms.pending?.markdown, Self.brief)
        store.guideStages.isShown = true
        XCTAssertNil(store.briefConfirms.pending)
        store.guideStages.isShown = false
        store.briefConfirms.resolve(try XCTUnwrap(store.briefConfirms.pending), confirmed: false)
        let confirmed = try await answer.value
        XCTAssertFalse(confirmed)
    }

    /// With its stage gone a request must not wait for a button nobody has.
    func testARequestOutlivesItsStageOnlyWithACard() async throws {
        let store = makeStore(), shop = try project("shop", brief: Self.brief), tab = store.newSession(in: shop.root).id
        preferences.setProjectSettings(shop.root.path, ProjectSettings(guided: true))
        let answer = asking(store, shop, tab)
        await until("asked") { store.briefCards[tab] != nil }
        XCTAssertNil(store.briefConfirms.pending)
        preferences.guideMode = .developer
        store.maintenanceTickForTesting()
        XCTAssertNotNil(store.briefConfirms.pending, "the person writes code after all, and the project is still guided")
        preferences.guideMode = .guided
        store.maintenanceTickForTesting()
        XCTAssertNil(store.briefConfirms.pending)
        preferences.setProjectSettings(shop.root.path, ProjectSettings(guided: false))
        do {
            _ = try await answer.value
            XCTFail("nobody could have answered")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    /// A stage shows one brief. Another project's card, or a worker's, has nowhere else to go.
    func testOnlyTheTabsOwnBriefIsOnItsStage() async throws {
        let store = makeStore(), shop = try project("shop", brief: Self.brief), bar = try project("bar", brief: "# Bar\n")
        let tab = store.newSession(in: shop.root).id, worker = store.newSession(in: bar.root, swarmAgent: true).id
        store.briefConfirms.post(project: shop.root, tab: tab, askers: [tab])
        store.briefConfirms.post(project: bar.root, tab: worker, askers: [worker])
        XCTAssertEqual(store.briefConfirms.pending?.project.lastPathComponent, "bar", "the first in line is on a stage, so the next one gets the card")
        store.briefConfirms.resolve(try XCTUnwrap(store.briefConfirms.pending), confirmed: true)
        XCTAssertTrue(Brief.state(in: bar).isConfirmed)
        XCTAssertFalse(Brief.state(in: shop).isConfirmed, "answering one answers no other")
        store.briefConfirms.post(project: bar.root, tab: tab, askers: [tab])
        XCTAssertNil(store.briefConfirms.pending)
        try write("# Bar, changed\n", to: bar)
        store.briefConfirms.post(project: bar.root, tab: tab, askers: [tab])
        XCTAssertEqual(store.briefConfirms.pending?.project.lastPathComponent, "bar", "asked by a tab whose stage shows another")
    }

    private static let whole = "# Bread\n\n## What it is\nA page.\n\n## Who it's for\nRegulars.\n\n## In the first version\nOrders.\n\n## Not yet\nDelivery.\n\n## What it costs\nFree.\n"

    /// The skill need not ask: the plan is whole, so the button is there, and its answer is typed.
    func testApprovingAPlanNobodyAskedAboutTellsTheAgent() async throws {
        let store = makeStore(), shop = try project("shop", brief: Self.whole), tab = store.newSession(in: shop.root).id
        be(.idle, tab, in: store)
        spy.events = []
        let stage = try XCTUnwrap(store.guideStages.byTab[tab])
        try await read(stage)
        stage.approve(digest: digest(Self.whole))
        XCTAssertEqual(spy.sent, [BriefAnswer.confirmed])
        XCTAssertEqual(stage.keys, [])
    }

    func testKeepingTheOldPlanAnswersTheCommandAndTellsTheAgentWhy() async throws {
        let store = makeStore(), shop = try project("shop", brief: Self.whole), tab = store.newSession(in: shop.root).id
        try Brief.confirm(in: shop, via: "stage", now: Date())
        try write("# Cake\n", to: shop)
        be(.busy, tab, in: store)
        let stage = try XCTUnwrap(store.guideStages.byTab[tab]), answer = asking(store, shop, tab)
        XCTAssertEqual(stage.approval, .changed(digest: digest("# Cake\n")))
        await until("asked") { store.briefCards[tab] != nil }
        spy.events = []
        try await read(stage)
        stage.keepOldPlan(digest: digest("# Cake\n"))
        let confirmed = try await answer.value
        XCTAssertFalse(confirmed, "the change was not approved, though the brief is")
        XCTAssertEqual(try String(contentsOf: shop.briefURL, encoding: .utf8), Self.whole)
        XCTAssertTrue(Brief.state(in: shop).isConfirmed)
        XCTAssertEqual(spy.sent, [BriefAnswer.keptOld], "the exit code cannot say it")
        XCTAssertEqual(stage.approval, .approved)
    }

    // MARK: The gate

    private func origin(_ text: String) -> TurnOrigin {
        let record = ["type": "user", "uuid": "u1", "message": ["role": "user", "content": text]] as [String: Any]
        let line = String(decoding: (try? JSONSerialization.data(withJSONObject: record)) ?? Data(), as: UTF8.self)
        return StoreGuideGateSeams.origin(in: [SourceLine(offset: 0, text: line)], agent: .claude)
    }

    /// After a key the person has spoken, so the gate may redirect the agent once more. After one of Flight
    /// Deck's own messages nobody has.
    func testAKeyIsThePersonSpeakingAndTheStagesOwnWordsAreNot() {
        for key in StageRules.standardKeys(afterQuestion: true) + StageRules.standardKeys(afterQuestion: false) + [regulars] {
            XCTAssertNotNil(origin(key.says).person, key.says)
        }
        for own in [BriefAnswer.confirmed, BriefAnswer.keptOld, GuideLaunch.openingWords, "<command-name>/fd:new-project</command-name>"] {
            XCTAssertEqual(origin(own), TurnOrigin(person: nil, hasFollowUp: false), own)
        }
        XCTAssertTrue(BriefAnswer.confirmed.hasPrefix(StageRules.ownPrefix), "which no key may start with")
        XCTAssertTrue(GuideGate.followUpPrefix.hasPrefix(StageRules.ownPrefix))
    }
}
