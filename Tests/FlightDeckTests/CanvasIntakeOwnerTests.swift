import XCTest
import FleetKit
@testable import FlightDeck

// Task 10: a canvas an intake owns. Runner tokens are stateless HMACs (`ControlEnvironment.intakeRunnerToken`), minted here by
// the tests the way Planning v2's runner launch will mint them; these tests show the socket verifies and scopes them, not that P1 mints them.
@MainActor
final class CanvasIntakeOwnerTests: XCTestCase {
    final class Runtime: CanvasEngineRuntime {
        let replay: () throws -> Void
        var commands: [String] = []
        var handler: (String) throws -> String = { _ in "{}" }
        var gate: CheckedContinuation<Void, Never>?
        var hold = false
        init(_ replay: @escaping () throws -> Void) { self.replay = replay }
        func boot() async throws { if hold { await withCheckedContinuation { gate = $0 } }; try replay() }
        func submit(_ command: String) async throws -> String { commands.append(command); return try handler(command) }
        func show() {}; func closeView() {}; func stop() {}
    }
    let intake = UUID(), otherIntake = UUID(), project = UUID(), tab = UUID()
    var root: URL!
    var runtimes: [Runtime] = []
    /// The registered document of each canvas made through `canvasID`, which is what an honest engine reports in its manifest.
    var documents: [String: String] = [:]
    override func setUp() { root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-intake-" + UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    func makeService(enabled: @escaping () -> Bool = { true }, configure: ((Runtime) -> Void)? = nil) -> CanvasControl {
        let service = CanvasControl(root: root, resources: root, enabled: enabled, ownerProject: { [tab, project] in $0 == tab ? project : nil })
        service.intakeProject = { [intake, otherIntake, project] in $0 == intake || $0 == otherIntake ? project : nil }
        service.runtimeFactory = { [unowned self] _, _, _, replay, _ in let made = Runtime(replay); configure?(made); self.runtimes.append(made); return made }
        return service
    }
    func create(_ service: CanvasControl, intake: UUID? = nil, visual: String = "pairing", as caller: ControlCaller? = nil, scope: ControlScopeLevel = .full) async throws -> CanvasJSON {
        let id = intake ?? self.intake
        return try CanvasJSON.parse(Data(try await service.request(.init(operation: "create", intake: id, visual: visual), caller: caller ?? .intakeRunner(id), scope: scope).utf8))
    }
    func canvasID(_ service: CanvasControl, visual: String = "pairing", intake: UUID? = nil) async throws -> String {
        let reply = try await create(service, intake: intake, visual: visual)
        let id = try XCTUnwrap(reply["canvasId"]?.text); documents[id] = reply["documentId"]?.text
        return id
    }
    func ok(_ message: String = "", file: StaticString = #filePath, line: UInt = #line, _ work: () async throws -> String) async {
        do { _ = try await work() } catch { XCTFail("\(message) \(error)", file: file, line: line) }
    }
    func tabCanvasID(_ service: CanvasControl) async throws -> String {
        let reply = try await service.request(.init(operation: "create"), caller: .session(tab), scope: .ownSession)
        return try XCTUnwrap(CanvasJSON.parse(Data(reply.utf8))["canvasId"]?.text)
    }
    func refused(_ code: String, _ work: () async throws -> Any, file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await work(); XCTFail("expected \(code)", file: file, line: line) }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, code, file: file, line: line) }
        catch { XCTFail("\(error)", file: file, line: line) }
    }

    // MARK: create, attach, reopen
    func testCreateIsIdempotentOnIntakeAndVisualAndSurvivesRestart() async throws {
        let service = makeService()
        let first = try await create(service)
        let id = try XCTUnwrap(first["canvasId"]?.text)
        XCTAssertEqual(first["owner"]?["kind"]?.text, "intake"); XCTAssertEqual(first["owner"]?["intakeId"]?.text, intake.uuidString)
        XCTAssertEqual(first["owner"]?["visualId"]?.text, "pairing"); XCTAssertEqual(first["owner"]?["projectId"]?.text, project.uuidString)
        XCTAssertNotNil(first["documentId"]?.text); XCTAssertNotNil(first["state"]?.text)
        let repeated = try await canvasID(service), settings = try await canvasID(service, visual: "settings"), other = try await canvasID(service, intake: otherIntake)
        XCTAssertEqual(repeated, id, "same (intake, visual) is the same canvas")
        XCTAssertNotEqual(settings, id, "another visual is another canvas")
        XCTAssertNotEqual(other, id, "another intake never shares one")
        let restarted = makeService()
        let again = try await create(restarted)
        XCTAssertEqual(again["canvasId"]?.text, id, "reopening after an app restart finds the same canvas")
        XCTAssertEqual(again["documentId"]?.text, first["documentId"]?.text)
        let records = try JSONDecoder().decode([CanvasControl.Registration].self, from: Data(contentsOf: root.appendingPathComponent("canvases.json")))
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.first { $0.canvasId == id }?.owner, CanvasControl.Owner(kind: "intake", intakeId: intake, visualId: "pairing", projectId: project))
    }
    func testACanvasMadeBeforeCompsStillLoadsWithNoOwner() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased(), doc = UUID().uuidString.lowercased()
        try Data(#"[{"canvasId":"\#(id)","documentId":"\#(doc)","sessionId":"\#(tab.uuidString)","projectId":"\#(project.uuidString)"}]"#.utf8).write(to: root.appendingPathComponent("canvases.json"))
        let status = try CanvasJSON.parse(Data(try await makeService().request(.init(operation: "status", canvasId: id), caller: .session(tab), scope: .ownSession).utf8))
        XCTAssertEqual(status["canvasId"]?.text, id); XCTAssertTrue(status["owner"]?.isNull == true)
    }
    func testClosingATabNeverDeletesACanvasOrItsHistory() async throws {
        var open = true
        let service = CanvasControl(root: root, resources: root, enabled: { true }, ownerProject: { [tab, project] in open && $0 == tab ? project : nil })
        service.runtimeFactory = { _, _, _, replay, _ in Runtime(replay) }
        let tabCanvas = try await tabCanvasID(service)
        service.intakeProject = { [intake, project] in $0 == intake ? project : nil }
        let intakeCanvas = try await canvasID(service)
        open = false   // the tab is closed
        await ok("") { try await service.request(.init(operation: "read", canvasId: tabCanvas), caller: .human, scope: .full) }
        await ok("") { try await service.request(.init(operation: "export", canvasId: tabCanvas), caller: .human, scope: .full) }
        await ok("an intake canvas never depended on a tab") { try await service.request(.init(operation: "status", canvasId: intakeCanvas), caller: .intakeRunner(intake), scope: .ownSession) }
        let records = try JSONDecoder().decode([CanvasControl.Registration].self, from: Data(contentsOf: root.appendingPathComponent("canvases.json")))
        XCTAssertEqual(Set(records.map(\.canvasId)), [tabCanvas, intakeCanvas])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(tabCanvas).path), "history directory still there")
    }
    func testCreateRefusesAnUnknownIntakeAndHalfAnOwner() async throws {
        let service = makeService()
        await refused("out_of_scope") { try await service.appRequest(.init(operation: "create", intake: UUID(), visual: "v")) }
        for bad in [WireCanvasRequest(operation: "create", intake: intake), WireCanvasRequest(operation: "create", visual: "v"), WireCanvasRequest(operation: "create", intake: intake, visual: "../x"),
                    WireCanvasRequest(operation: "create", intake: intake, visual: ""), WireCanvasRequest(operation: "create", session: tab, intake: intake, visual: "v")] {
            do { _ = try await service.request(bad, caller: .intakeRunner(intake), scope: .full); XCTFail("accepted \(bad)") } catch {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("canvases.json").path), "a refused create registered nothing")
    }

    // MARK: runner tokens and scope
    func testRunnerTokensAreStatelessHMACsOfTheIntakeAndTheControlSecret() {
        let secret = Data(repeating: 7, count: 32), other = Data(repeating: 8, count: 32)
        let token = ControlEnvironment.intakeRunnerToken(for: intake, secret: secret)
        XCTAssertTrue(token.hasPrefix("intake-runner:" + intake.uuidString + "."), token)
        XCTAssertEqual(token.split(separator: ".").count, 2)
        XCTAssertEqual(ControlEnvironment.intakeRunner(forToken: token, secret: secret), intake)
        XCTAssertEqual(ControlScope.caller(token: token, secret: secret), .intakeRunner(intake))
        XCTAssertEqual(ControlEnvironment.intakeRunnerToken(for: intake, secret: secret), token, "deterministic: nothing is stored")
        // Intake A's token is not intake B's: it names A, and changing the name breaks the MAC.
        let mac = String(token.split(separator: ".")[1])
        XCTAssertEqual(ControlScope.caller(token: token, secret: secret), .intakeRunner(intake)); XCTAssertNotEqual(ControlScope.caller(token: token, secret: secret), .intakeRunner(otherIntake))
        XCTAssertNil(ControlEnvironment.intakeRunner(forToken: "intake-runner:\(otherIntake.uuidString).\(mac)", secret: secret), "A's MAC under B's name")
        XCTAssertNotEqual(ControlEnvironment.intakeRunnerToken(for: otherIntake, secret: secret), token)
        // A different secret verifies nothing, either way round.
        XCTAssertNil(ControlEnvironment.intakeRunner(forToken: token, secret: other)); XCTAssertEqual(ControlScope.caller(token: token, secret: other), .invalid)
        XCTAssertNil(ControlEnvironment.intakeRunner(forToken: ControlEnvironment.intakeRunnerToken(for: intake, secret: other), secret: secret))
        // A tab token is not a runner, and a runner token is not a tab.
        let tabToken = ControlEnvironment.token(for: tab, secret: secret)
        XCTAssertNil(ControlEnvironment.intakeRunner(forToken: tabToken, secret: secret)); XCTAssertEqual(ControlScope.caller(token: tabToken, secret: secret), .session(tab))
        XCTAssertNil(ControlEnvironment.session(forToken: token, secret: secret)); XCTAssertNotEqual(ControlScope.caller(token: token, secret: secret), .session(intake))
        // A tab token with the runner prefix, a bare intake UUID MAC'd as a tab, and a tab UUID dressed as an intake are all refused.
        XCTAssertNil(ControlEnvironment.intakeRunner(forToken: "intake-runner:" + tabToken, secret: secret))
        XCTAssertNil(ControlEnvironment.intakeRunner(forToken: "intake-runner:\(tab.uuidString).\(String(tabToken.split(separator: ".")[1]))", secret: secret))
        // Malformed shapes.
        for bad in ["", "intake-runner:", "intake-runner:.", "intake-runner:" + intake.uuidString, "intake-runner:" + intake.uuidString + ".", token + ".extra", token + "0", String(token.dropLast()),
                    "intake-runner:" + intake.uuidString.lowercased() + "." + mac, "Intake-Runner:" + intake.uuidString + "." + mac, " " + token, "intake-runner:not-a-uuid.\(mac)"] {
            XCTAssertNil(ControlEnvironment.intakeRunner(forToken: bad, secret: secret), bad); XCTAssertEqual(ControlScope.caller(token: bad, secret: secret), .invalid, bad)
        }
        XCTAssertEqual(ControlScope.caller(token: nil, secret: secret), .human)
    }
    /// Every command and every request kind, at every scope level, for a verified runner of this intake. Only the canvas requests may pass.
    func testF1ARunnerIsOutOfScopeForEveryNonCanvasCommandAndRequestAtEveryScope() {
        let runner = ControlCaller.intakeRunner(intake), me = UUID(), token = UUID()
        let commands: [FleetCommand] = [.markRead(id: me), .markUnread(id: me), .closeSession(id: me), .reopenClosed(session: me), .viewing(session: me), .viewing(session: nil), .renameSession(id: me, title: "x"),
            .setProjectCollapsed(id: me, isCollapsed: true), .bookmark(id: me, action: .keep), .newSession(project: me), .prompt(id: me, token: token, text: "x"), .abortPrompt(id: me, token: token), .intakeTape(id: intake, token: token, command: "play", stage: nil),
            .intakeDefaultPlay(id: intake, token: token, mode: "x"), .intakeRemoveNote(id: intake, token: token, noteID: me), .intakeSetNoteKind(id: intake, token: token, noteID: me, kind: "x"), .intakeChoose(id: intake, token: token, preset: "sketch"),
            .intakeStart(id: intake, token: token, preset: "sketch", config: IntakeWireCodingTests.config, base: IntakeWireCodingTests.config), .intakeRounds(id: intake, token: token, config: IntakeWireCodingTests.config, base: IntakeWireCodingTests.config),
            .intakeCreate(id: intake, token: token, project: me, intent: "x"), .intakeReviewOp(id: intake, token: token, op: 0, action: "drop"),
            .intakeReviewEdit(id: intake, token: token, action: "undo", task: nil, fields: nil, other: nil), .intakeRelease(id: intake, token: token), .intakeSendBack(id: intake, token: token, note: "x", chosen: []),
            .swarmStart(project: me, token: token, intake: nil, cap: nil, poolCaps: nil), .swarmStop(project: me)]
        let canvasRead = WireCanvasRequest(operation: "status", canvasId: "c"), canvasWrite = WireCanvasRequest(operation: "apply", canvasId: "c", json: "{}")
        let requests: [FleetRequest] = [.bugReportOpen(WireBugReportDraft(kind: "bug", area: "tabs", title: "x", description: "y")), .bugReportStatus(id: me), .peer(WirePeerRequest(operation: "list")), .peer(WirePeerRequest(operation: "send", target: "x", message: "y")), .peer(WirePeerRequest(operation: "receive")),
            .timeline(session: me, anchor: .latest, limit: 5), .newSessionOptions(project: me), .recentlyClosed, .macEndpoints, .conversations, .search(query: "x", limit: 5), .openConversation(conversationID: "c", projectPath: "/p"),
            .intakeDetail(id: intake, ifNot: nil), .intakePlan(id: intake, checkpoint: nil, changes: false), .hostList, .hostInfo(name: "h"), .delegate(.ps), .delegate(.stop(run: "r")), .infra(.list(orphans: false)),
            .infra(.up(name: "n", cwd: "/p")), .accountList(session: me), .accountSwitch(session: me, target: "t"), .accountPick(session: me), .sessionMove(session: me, projectPath: "/p"), .intakeThreadGet(id: intake, threadID: me, since: nil), .intakeVisualFetch(id: intake, visualID: "v", revision: 1, part: "snapshot", offset: 0, limit: 64), .bookmarkRead(id: me, path: nil, offset: 0, limit: 64), .bookmarkAdd(WireBookmarkRequest(path: "/p/a.md")), .fileRead(session: me, path: "/etc/hosts", offset: 0, limit: 64), .intakeReview(id: intake), .intakeTasks(id: intake, fresh: true), .swarmOptions(project: me, intake: nil), .swarmWhy(project: me, task: "t"), .lock(WireLockRequest(op: "list")), .landing(WireLandingRequest(op: "status")), .intakeArchived(project: me), .slashCommands(session: me), .imageUpload(session: me, data: Data(), format: "png"), .guideConfirmBrief(project: "/p", wait: true), .guideStage(change: "{}"), .tower(TowerRequest(text: "x", token: token))]
        // A new request kind fails to compile here until it is given a sample, so the matrix cannot fall behind the wire.
        func kind(_ r: FleetRequest) -> String {
            switch r {
            case .peer: return "peer"; case .canvas: return "canvas"; case .timeline: return "timeline"; case .newSessionOptions: return "newSessionOptions"; case .recentlyClosed: return "recentlyClosed"
            case .macEndpoints: return "macEndpoints"; case .conversations: return "conversations"; case .search: return "search"; case .openConversation: return "openConversation"; case .intakeDetail: return "intakeDetail"
            case .intakePlan: return "intakePlan"; case .hostList: return "hostList"; case .hostInfo: return "hostInfo"; case .delegate: return "delegate"; case .infra: return "infra"; case .accountList: return "accountList"; case .accountSwitch: return "accountSwitch"; case .accountPick: return "accountPick"; case .sessionMove: return "sessionMove"
            case .intakeThreadGet: return "intakeThreadGet"; case .intakeReview: return "intakeReview"; case .intakeTasks: return "intakeTasks"; case .intakeArchived: return "intakeArchived"; case .intakeVisualFetch: return "intakeVisualFetch"; case .fileRead: return "fileRead"; case .bookmarkRead: return "bookmarkRead"; case .bookmarkAdd: return "bookmarkAdd"
            case .swarmOptions: return "swarmOptions"; case .swarmWhy: return "swarmWhy"; case .lock: return "lock"; case .landing: return "landing"; case .bugReportOpen: return "bugReportOpen"; case .bugReportStatus: return "bugReportStatus"; case .slashCommands: return "slashCommands"; case .imageUpload: return "imageUpload"; case .guideConfirmBrief: return "guideConfirmBrief"; case .guideStage: return "guideStage"; case .tower: return "tower"
            }
        }
        XCTAssertEqual(Set((requests + [.canvas(canvasRead)]).map(kind)).count, 38, "a sample of every request kind")
        for level in ControlScopeLevel.allCases {
            for command in commands { XCTAssertFalse(ControlScope.permits(command, level: level, caller: runner), "\(command) at \(level)") }
            for request in requests { XCTAssertFalse(ControlScope.permits(request, level: level, caller: runner), "\(request) at \(level)") }
            XCTAssertTrue(ControlScope.permits(.canvas(canvasRead), level: level, caller: runner), "intake canvas read at \(level)")
            XCTAssertEqual(ControlScope.permits(.canvas(canvasWrite), level: level, caller: runner), level != .readOnly, "intake canvas write at \(level)")
            // The shortcuts for others are unchanged.
            XCTAssertTrue(ControlScope.permits(.openConversation(conversationID: "c", projectPath: "/p"), level: level, caller: .human) == true)
        }
    }
    /// The wire answer, from a real socket, for a runner at every scope level: `out_of_scope` for each, whatever the arm.
    func testF1TheWireRefusesARunnerEverywhereButItsCanvasWithOutOfScope() async throws {
        let secret = Data(repeating: 5, count: 32), service = fleet(secret: secret, canvas: makeService())
        defer { service.stop() }
        let path = try socketDirectory().appendingPathComponent("control.sock")
        try await service.startLocal(at: path)
        let runner = ControlEnvironment.intakeRunnerToken(for: intake, secret: secret), me = UUID()
        let requests: [FleetRequest] = [.peer(WirePeerRequest(operation: "list")), .peer(WirePeerRequest(operation: "send", target: "x", message: "y")), .timeline(session: me, anchor: .latest, limit: 5),
            .recentlyClosed, .macEndpoints, .conversations, .search(query: "x", limit: 5), .openConversation(conversationID: "c", projectPath: "/p"), .intakeDetail(id: intake, ifNot: nil), .hostList, .hostInfo(name: "h"),
            .delegate(.ps), .delegate(.stop(run: "r")), .infra(.list(orphans: false)), .infra(.up(name: "n", cwd: "/p")), .accountList(session: me), .accountSwitch(session: me, target: "t"), .accountPick(session: me), .sessionMove(session: me, projectPath: "/p"), .intakeThreadGet(id: intake, threadID: me, since: nil), .intakeVisualFetch(id: intake, visualID: "v", revision: 1, part: "snapshot", offset: 0, limit: 64), .fileRead(session: me, path: "/etc/hosts", offset: 0, limit: 64), .bookmarkRead(id: me, path: nil, offset: 0, limit: 64), .bookmarkAdd(WireBookmarkRequest(path: "/p/a.md")), .intakeReview(id: intake), .intakeTasks(id: intake, fresh: true)]
        func answer(_ send: @escaping (FleetClient) -> Void) async -> String {
            let client = FleetClient(localCaller: runner), done = expectation(description: "answer")
            var code = "no answer"
            client.onReady = { send(client) }
            client.onFrame = { frame in switch frame { case .err(_, let c, _): code = c; done.fulfill(); case .snapshot, .event, .caughtUp: break; default: code = "served"; done.fulfill() } }
            client.connect(toLocal: path.path, lastSeq: 0)
            await fulfillment(of: [done], timeout: 5); client.disconnect()
            return code
        }
        for level in ControlScopeLevel.allCases {
            service.scopeLevel = { level }
            for request in requests { let code = await answer { _ = $0.send(request) }; XCTAssertEqual(code, "out_of_scope", "\(request) at \(level)") }
            for command in [FleetCommand.closeSession(id: me), .renameSession(id: me, title: "x"), .newSession(project: me), .intakeStart(id: intake, token: UUID(), preset: "sketch", config: IntakeWireCodingTests.config, base: IntakeWireCodingTests.config)] {
                let code = await answer { _ = $0.send(command) }; XCTAssertEqual(code, "out_of_scope", "\(command) at \(level)")
            }
        }
    }
    func testScopePolicyForRunners() {
        let write = FleetRequest.canvas(.init(operation: "apply", canvasId: "c", json: "{}")), read = FleetRequest.canvas(.init(operation: "status", canvasId: "c"))
        let runner = ControlCaller.intakeRunner(intake)
        XCTAssertTrue(ControlScope.permits(write, level: .full, caller: runner)); XCTAssertTrue(ControlScope.permits(write, level: .ownSession, caller: runner))
        XCTAssertFalse(ControlScope.permits(write, level: .readOnly, caller: runner), "a read-only scope refuses a runner's writes")
        XCTAssertTrue(ControlScope.permits(read, level: .readOnly, caller: runner))
        for command in [FleetCommand.closeSession(id: tab), .markRead(id: tab)] { XCTAssertFalse(ControlScope.permits(command, level: .ownSession, caller: runner), "a runner has no tab to command") }
        XCTAssertFalse(ControlScope.permits(.canvas(.init(operation: "export-checkpoint", canvasId: "c", checkpointId: "x", out: "/tmp/x")), level: .readOnly, caller: runner), "export writes files, so it is not a read")
    }
    func testAnIntakeCanvasRefusesEveryCallerButItsRunnerAndTheApp() async throws {
        let service = makeService(configure: { $0.handler = { _ in "{}" } })
        let id = try await canvasID(service)
        let out = root.appendingPathComponent("never").path
        let operations: [WireCanvasRequest] = ["read", "export", "status", "open"].map { WireCanvasRequest(operation: $0, canvasId: id) } + [
            .init(operation: "apply", canvasId: id, json: "{}"), .init(operation: "stream", canvasId: id, json: #"{"v":1,"stream":"s","seq":1,"data":""}"#),
            .init(operation: "export-checkpoint", canvasId: id, checkpointId: "pairing-r1", out: out), .init(operation: "snapshot", canvasId: id, checkpointId: "pairing-r1", out: out)]
        let strangers: [ControlCaller] = [.session(tab), .intakeRunner(otherIntake), .human, .invalid]
        for caller in strangers { for scope in [ControlScopeLevel.full, .ownSession, .readOnly] { for request in operations {
            do { _ = try await service.request(request, caller: caller, scope: scope); XCTFail("\(caller) \(scope) \(request.operation) reached an intake canvas") }
            catch let error as CanvasControlError { XCTAssertEqual(error.code, "out_of_scope", "\(caller) \(scope) \(request.operation)") }
        } } }
        for scope in [ControlScopeLevel.full, .ownSession] {
            for request in operations.prefix(4) { await ok("owner runner \(request.operation)") { try await service.request(request, caller: .intakeRunner(intake), scope: scope) } }
        }
        for request in operations.prefix(4) { await ok("app \(request.operation)") { try await service.appRequest(request) } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out), "a refused export wrote something")
        // A tab's canvas is not a runner's either.
        let tabCanvas = try await tabCanvasID(service)
        await refused("out_of_scope") { try await service.request(.init(operation: "read", canvasId: tabCanvas), caller: .intakeRunner(intake), scope: .full) }
        // A runner makes no canvas for another intake, nor a tab's.
        await refused("out_of_scope") { try await service.request(.init(operation: "create", intake: otherIntake, visual: "v"), caller: .intakeRunner(intake), scope: .full) }
        await refused("out_of_scope") { try await service.request(.init(operation: "create", intake: intake, visual: "v"), caller: .session(tab), scope: .full) }
        await refused("out_of_scope") { try await service.request(.init(operation: "create"), caller: .intakeRunner(intake), scope: .full) }
    }
    func testCanvasDisabledRefusesIntakeWritesButNotReads() async throws {
        var on = true
        let service = makeService(enabled: { on })
        let id = try await canvasID(service); on = false
        await refused("canvas_disabled") { try await self.create(service) }
        await refused("canvas_disabled") { try await service.request(.init(operation: "export-checkpoint", canvasId: id, checkpointId: "x", out: self.root.appendingPathComponent("o").path), caller: .intakeRunner(intake), scope: .full) }
        await ok("") { try await service.request(.init(operation: "read", canvasId: id), caller: .intakeRunner(intake), scope: .full) }
    }

    // MARK: export and snapshot through the control
    static func plan(canvas: String, document: String) -> String {
        let tree = String(repeating: "a", count: 64), home = "<p>home</p>", settings = "<p>settings</p>"
        let files = #"{"home@phone.html":"\#(CanvasBlobStore.hash(Data(home.utf8)))","settings@phone.html":"\#(CanvasBlobStore.hash(Data(settings.utf8)))"}"#
        let manifest = #"{"format":"flightdeck-checkpoint-export","canvasId":"\#(canvas)","documentId":"\#(document)","branchId":"main","checkpointId":"pairing-r1","screens":[{"id":"home","label":"Home"},{"id":"settings","label":"Settings"}],"viewports":[{"id":"phone","profile":"p","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"phone","pages":{"home@phone":"home@phone.html","settings@phone":"settings@phone.html"},"entry":"home@phone.html","hashes":{"treeHash":"\#(tree)","files":\#(files)}}"#
        return #"{"checkpointId":"pairing-r1","treeHash":"\#(tree)","entry":"home@phone.html","html":[{"path":"home@phone.html","html":"<p>home</p>"},{"path":"settings@phone.html","html":"<p>settings</p>"}],"assets":[],"checkpointJson":\#(CanvasJSON.string(manifest).json)}"#
    }
    /// The engine of a canvas answers `checkpoint.export` for the checkpoint it was asked about, naming itself.
    func serve(_ service: CanvasControl, canvas: String, html: String? = nil) {
        let document = documents[canvas] ?? "unknown"
        runtimes.last?.handler = { [unowned self] command in
            if Self.isList(command) { return Self.listReply(self.listed) }
            let asked = (try? CanvasJSON.parse(Data(command.utf8)))?["checkpointId"]?.text ?? "pairing-r1"
            return Self.plan(canvas: canvas, document: document).replacingOccurrences(of: "pairing-r1", with: asked)
        }
    }
    /// What the stub engine's `checkpoint.list` names: the checkpoints a user made. A history capture is never in it.
    var listed = ["pairing-r1", "pairing-r2"]
    static func isList(_ command: String) -> Bool { command.contains(#""kind":"checkpoint.list""#) }
    static func listReply(_ ids: [String]) -> String { #"{"checkpoints":[\#(ids.map { #"{"id":"\#($0)","branchId":"main"}"# }.joined(separator: ","))]}"# }
    func exportCalls(_ runtime: Runtime?) -> Int { runtime?.commands.filter { !Self.isList($0) }.count ?? 0 }
    func exportRequest(_ id: String, out: URL, checkpoint: String = "pairing-r1") -> WireCanvasRequest { .init(operation: "export-checkpoint", canvasId: id, checkpointId: checkpoint, out: out.path) }
    func testExportCheckpointWritesOnlyThePlanInsideOutAndAnswersEntryFilesCheckpointAndTree() async throws {
        let service = makeService()
        let id = try await canvasID(service); serve(service, canvas: id)   // the engine answers for the checkpoint it was asked about
        try await service.coordinator(forTesting: id)?.waitForBoot()
        let out = root.appendingPathComponent("export")
        let reply = try CanvasJSON.parse(Data(try await service.request(exportRequest(id, out: out), caller: .intakeRunner(intake), scope: .ownSession).utf8))
        XCTAssertEqual(reply["entry"]?.text, "home@phone.html"); XCTAssertEqual(reply["checkpointId"]?.text, "pairing-r1"); XCTAssertEqual(reply["treeHash"]?.text, String(repeating: "a", count: 64))
        XCTAssertEqual(reply["files"]?.list?.compactMap(\.text), ["checkpoint.json", "home@phone.html", "settings@phone.html"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: out.path)), ["checkpoint.json", "home@phone.html", "settings@phone.html"])
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("home@phone.html")), "<p>home</p>")
        XCTAssertEqual(runtimes.last?.commands.count, 1)
        let sent = try CanvasJSON.parse(Data(try XCTUnwrap(runtimes.last?.commands.first).utf8))
        XCTAssertEqual(sent["kind"]?.text, "checkpoint.export", "a query: it cannot commit anything")
        // A repeat into the same folder is the same export; another checkpoint is refused.
        await ok("") { try await service.appRequest(exportRequest(id, out: out)) }
        await refused("out_unavailable") { try await service.appRequest(self.exportRequest(id, out: out, checkpoint: "pairing-r2")) }
    }
    func testF3TwoIntakesCanvasesWithTheSameCheckpointIDCannotOverwriteEachOthersExport() async throws {
        let service = makeService()
        let a = try await canvasID(service); serve(service, canvas: a)
        let out = root.appendingPathComponent("shared")
        try await service.coordinator(forTesting: a)?.waitForBoot()
        await ok("A exports") { try await service.appRequest(self.exportRequest(a, out: out)) }
        let bCanvas = try await canvasID(service, visual: "settings")
        runtimes.last?.handler = { command in
            let asked = (try? CanvasJSON.parse(Data(command.utf8)))?["checkpointId"]?.text ?? "pairing-r1"
            return Self.plan(canvas: bCanvas, document: self.documents[bCanvas] ?? "?").replacingOccurrences(of: "pairing-r1", with: asked)
        }
        try await service.coordinator(forTesting: bCanvas)?.waitForBoot()
        await refused("out_unavailable") { try await service.appRequest(self.exportRequest(bCanvas, out: out)) }
        XCTAssertEqual(try CanvasExportManifest.read(out).canvasId, a, "A's export still names A")
    }
    func testF2cATamperedCachedExportIsRefusedAndNeverReplacedWhileAVerifiedOneIsReusedWithoutTheEngine() async throws {
        let service = makeService(), renderer = Renderer()
        service.snapshotRenderer = renderer
        let id = try await canvasID(service); serve(service, canvas: id)
        try await service.coordinator(forTesting: id)?.waitForBoot()
        let request = WireCanvasRequest(operation: "snapshot", canvasId: id, checkpointId: "pairing-r1", out: root.appendingPathComponent("shots").path)
        await ok("first snapshot") { try await service.appRequest(request) }
        XCTAssertEqual(exportCalls(runtimes.last), 1)
        // The engine can no longer draw this (an older implementation): a verified cache is still used, and no old code runs. It still names its user checkpoints.
        runtimes.last?.handler = { command in
            if Self.isList(command) { return Self.listReply(["pairing-r1"]) }
            throw CanvasControlError(code: "version_missing", message: "pinned implementation unavailable")
        }
        await ok("verified cache reused") { try await service.appRequest(request) }
        let folder = CanvasExportCache(root: root.appendingPathComponent("exports")).folder(canvasId: id, checkpointId: "pairing-r1")
        _ = try await service.exportFolder(canvasId: id, checkpointId: "pairing-r1")
        XCTAssertEqual(exportCalls(runtimes.last), 1, "a verified historical cache never asks the engine to draw or export")
        // The same pages, but a manifest that now claims another document: refused, not served, not silently rewritten.
        let url = folder.appendingPathComponent("checkpoint.json")
        let original = try String(contentsOf: url, encoding: .utf8)
        let tampered = original.replacingOccurrences(of: "\"documentId\":\"\(documents[id]!)\"", with: "\"documentId\":\"doc-evil\"")
        XCTAssertNotEqual(tampered, original); try Data(tampered.utf8).write(to: url)
        let calls = renderer.calls.count
        await refused("export_cache_invalid") { try await service.appRequest(request) }
        await refused("export_cache_invalid") { try await service.exportFolder(canvasId: id, checkpointId: "pairing-r1") }
        XCTAssertEqual(renderer.calls.count, calls, "a tampered export was rendered")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), tampered, "refused, and not replaced")
        XCTAssertEqual(exportCalls(runtimes.last), 1, "the engine was not asked to quietly rebuild it")
    }
    func testExportRefusalsFromTheEngineReachTheCaller() async throws {
        for code in ["version_missing", "checkpoint_missing", "export_too_large", "render_refused"] {
            let service = makeService()
            let id = try await canvasID(service); runtimes.last?.handler = { _ in throw CanvasControlError(code: code, message: "engine said \(code)") }
            try await service.coordinator(forTesting: id)?.waitForBoot()
            let out = root.appendingPathComponent("o-" + code)
            await refused(code) { try await service.appRequest(self.exportRequest(id, out: out)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "\(code): a refused export left files")
        }
    }
    /// Ruling 2: the engine refuses a history capture ID (`checkpoint_internal`) on every public checkpoint-ID path, and native passes that refusal on
    /// unchanged and leaves nothing behind: `export-checkpoint` and `snapshot` (both reach the engine through `exportFolder`'s plan), and `apply` of
    /// the raw inspect / export / restore-preview commands.
    func testAHistoryCaptureIDRefusalFromTheEngineReachesEveryNativePath() async throws {
        let capture = "history-" + String(repeating: "a", count: 64)
        let service = makeService()
        let id = try await canvasID(service); runtimes.last?.handler = { _ in throw CanvasControlError(code: "checkpoint_internal", message: "history captures are internal") }
        try await service.coordinator(forTesting: id)?.waitForBoot()
        let out = root.appendingPathComponent("capture-out")
        await refused("checkpoint_internal") { try await service.appRequest(.init(operation: "export-checkpoint", canvasId: id, checkpointId: capture, out: out.path)) }
        await refused("checkpoint_internal") { try await service.appRequest(.init(operation: "snapshot", canvasId: id, checkpointId: capture, out: out.path)) }
        await refused("checkpoint_internal") { try await service.exportFolder(canvasId: id, checkpointId: capture) }
        for command in [#"{"kind":"checkpoint.inspect","checkpointId":"\#(capture)"}"#, #"{"kind":"checkpoint.export","checkpointId":"\#(capture)"}"#,
                        #"{"kind":"restore.preview","request":{"checkpointId":"\#(capture)"}}"#] {
            await refused("checkpoint_internal") { try await service.appRequest(.init(operation: "apply", canvasId: id, json: command)) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "a refused capture export left files")
    }
    /// Ruling 2 and the cache: a build before captures became internal could have cached a capture's export. The cache must not be served for an ID the engine does not list as
    /// a user checkpoint, a user checkpoint's cache is still served, and a caller refused on a miss is refused the same way on a hit.
    func testAValidCachedExportOfAHistoryCaptureIsRefusedNotServedWhileAUserCheckpointsCacheIs() async throws {
        let capture = "history-" + String(repeating: "b", count: 64)
        let service = makeService(), renderer = Renderer()
        service.snapshotRenderer = renderer
        let id = try await canvasID(service); serve(service, canvas: id)
        try await service.coordinator(forTesting: id)?.waitForBoot()
        // What the old build did: the capture was exportable, so its folder was cached and signed.
        _ = try await service.exportFolder(canvasId: id, checkpointId: "pairing-r1")
        listed = ["pairing-r1", capture]
        _ = try await service.exportFolder(canvasId: id, checkpointId: capture)
        let cache = CanvasExportCache(root: root.appendingPathComponent("exports"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.folder(canvasId: id, checkpointId: capture).path), "the pre-fix capture cache exists")
        listed = ["pairing-r1"]                                   // the fixed engine: a capture is never listed
        let shots = root.appendingPathComponent("shots")
        let calls = renderer.calls.count
        await refused("checkpoint_internal") { try await service.appRequest(.init(operation: "snapshot", canvasId: id, checkpointId: capture, out: shots.path)) }
        await refused("checkpoint_internal") { try await service.exportFolder(canvasId: id, checkpointId: capture) }
        XCTAssertEqual(renderer.calls.count, calls, "a cached capture was rendered")
        XCTAssertFalse(FileManager.default.fileExists(atPath: shots.path))
        await ok("a user checkpoint's historical cache is still served") { try await service.appRequest(.init(operation: "snapshot", canvasId: id, checkpointId: "pairing-r1", out: shots.path)) }
        XCTAssertEqual(renderer.calls.count, calls + 1)
    }
    func testACallerRefusedOnACacheMissIsRefusedTheSameWayOnAHit() async throws {
        let service = makeService(), renderer = Renderer()
        service.snapshotRenderer = renderer
        let id = try await canvasID(service); serve(service, canvas: id)
        try await service.coordinator(forTesting: id)?.waitForBoot()
        _ = try await service.exportFolder(canvasId: id, checkpointId: "pairing-r1")           // pairing-r1 is cached, pairing-r2 is not
        let stranger = ControlCaller.intakeRunner(otherIntake)
        let hit = WireCanvasRequest(operation: "snapshot", canvasId: id, checkpointId: "pairing-r1", out: root.appendingPathComponent("hit").path)
        let miss = WireCanvasRequest(operation: "snapshot", canvasId: id, checkpointId: "pairing-r2", out: root.appendingPathComponent("miss").path)
        var codes: [String] = []
        for request in [hit, miss] {
            do { _ = try await service.request(request, caller: stranger, scope: .full); XCTFail("a caller outside the intake was served") }
            catch let error as CanvasControlError { codes.append(error.code) }
        }
        XCTAssertEqual(codes, ["out_of_scope", "out_of_scope"], "the cache answers nobody the engine path would refuse")
        XCTAssertEqual(renderer.calls.count, 0)
    }
    func testEngineNotReadyDuringReviewIsRefusedWithNothingQueued() async throws {
        let service = makeService(configure: { $0.hold = true })
        let id = try await canvasID(service); serve(service, canvas: id)
        let out = root.appendingPathComponent("early")
        await refused("engine_not_ready") { try await service.request(self.exportRequest(id, out: out), caller: .intakeRunner(self.intake), scope: .full) }
        await refused("engine_not_ready") { try await service.appRequest(.init(operation: "snapshot", canvasId: id, checkpointId: "pairing-r1", out: out.path)) }
        XCTAssertEqual(runtimes.last?.commands, [], "no hidden queue: nothing reached the engine while it was replaying")
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        let runtime = try XCTUnwrap(runtimes.last)
        for _ in 0..<500 where runtime.gate == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        runtime.gate?.resume(); try await service.coordinator(forTesting: id)?.waitForBoot()
        await ok("the same request succeeds once ready") { try await service.request(exportRequest(id, out: out), caller: .intakeRunner(intake), scope: .full) }
    }
    final class Renderer: CanvasSnapshotRendering {
        var calls: [(URL, [String], [String], URL)] = []
        func render(folder: URL, screens: [String], viewports: [String], to out: URL) async throws -> [CanvasSnapshotResult] {
            calls.append((folder, screens, viewports, out))
            return [CanvasSnapshotResult(screen: "home", viewport: "phone", file: "snapshot@home-phone.png", width: 390, height: 844, pixelWidth: 780, pixelHeight: 1688, samples: 3, attempts: 1, layout: "abc", fonts: "loaded", scrollHeight: 844, nonBlank: true)]
        }
    }
    func testSnapshotExportsOnceVerifiesTheFolderAndForwardsTheSelection() async throws {
        let service = makeService(), renderer = Renderer()
        service.snapshotRenderer = renderer
        let id = try await canvasID(service); serve(service, canvas: id)
        try await service.coordinator(forTesting: id)?.waitForBoot()
        let out = root.appendingPathComponent("shots")
        let request = WireCanvasRequest(operation: "snapshot", canvasId: id, checkpointId: "pairing-r1", out: out.path, screens: ["home"], viewports: ["phone"])
        let reply = try CanvasJSON.parse(Data(try await service.request(request, caller: .intakeRunner(intake), scope: .full).utf8))
        XCTAssertEqual(reply["files"]?.list?.compactMap(\.text), ["snapshot@home-phone.png"])
        XCTAssertEqual(renderer.calls.count, 1); XCTAssertEqual(renderer.calls[0].1, ["home"]); XCTAssertEqual(renderer.calls[0].2, ["phone"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: renderer.calls[0].0.appendingPathComponent("checkpoint.json").path), "snapshots render from an exported folder")
        XCTAssertEqual(runtimes.last?.commands.count, 1)
        // The folder is reused while its files still verify: a second snapshot asks the engine for nothing.
        _ = try await service.appRequest(request)
        XCTAssertEqual(renderer.calls[1].0, renderer.calls[0].0)
        XCTAssertEqual(exportCalls(runtimes.last), 1, "an immutable checkpoint is exported once (a cache hit only asks which checkpoints are the user's)")
    }

    // MARK: transport validation
    func testWireAndValidationForTheNewOperations() throws {
        let old = try JSONDecoder().decode(WireCanvasRequest.self, from: Data(#"{"version":1,"operation":"status","canvasId":"c"}"#.utf8))
        XCTAssertNil(old.intake); XCTAssertNil(old.out)
        let encoded = String(decoding: try JSONEncoder().encode(WireCanvasRequest(operation: "status", canvasId: "c")), as: UTF8.self)
        for key in ["intake", "visual", "checkpointId", "out", "screens", "viewports"] { XCTAssertFalse(encoded.contains(key), "an old request grew a \(key) field") }
        let full = WireCanvasRequest(operation: "snapshot", canvasId: "c", checkpointId: "p-r1", out: "/tmp/x", screens: ["a"], viewports: ["b"])
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(FleetRequest.canvas(full))), .canvas(full))
        XCTAssertNoThrow(try CanvasCommands.validate(full))
        let bad: [WireCanvasRequest] = [.init(operation: "snapshot", canvasId: "c", out: "/tmp/x"), .init(operation: "snapshot", canvasId: "c", checkpointId: "p"),
            .init(operation: "export-checkpoint", canvasId: "c", checkpointId: "p", out: "/tmp/x", screens: ["a"]), .init(operation: "snapshot", canvasId: "c", checkpointId: "p", out: "/tmp/x", screens: ["../a"]),
            .init(operation: "status", canvasId: "c", out: "/tmp/x"), .init(operation: "status", canvasId: "c", intake: UUID(), visual: "v"), .init(operation: "export-checkpoint", canvasId: "c", json: "{}", checkpointId: "p", out: "/tmp/x")]
        for request in bad { XCTAssertThrowsError(try CanvasCommands.validate(request), "\(request)") }
        XCTAssertFalse(full.isReadOnly)
    }

    // MARK: over the real local control socket
    private func fleet(secret: Data, canvas: CanvasControl) -> FleetService {
        let service = FleetService(store: SessionStore(provider: StubProvider(), persistence: nil), preferences: PreferencesStore(persistence: nil), armer: PairingArmer(), controlSecret: secret)
        service.canvas = canvas; service.scopeLevel = { .ownSession }
        return service
    }
    private func ask(_ path: URL, token: String, _ request: WireCanvasRequest) async -> ServerFrame? {
        let client = FleetClient(localCaller: token), done = expectation(description: "reply \(token.prefix(12))")
        var reply: ServerFrame?
        client.onReady = { _ = client.send(.canvas(request)) }
        client.onFrame = { frame in switch frame { case .canvas, .err: reply = frame; done.fulfill(); default: break } }
        client.connect(toLocal: path.path, lastSeq: 0)
        await fulfillment(of: [done], timeout: 5); client.disconnect()
        return reply
    }
    private func socketDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }
    func testARunnerTokenReachesItsCanvasOverTheLocalSocketAndNothingElseDoes() async throws {
        let secret = Data(repeating: 3, count: 32), service = fleet(secret: secret, canvas: makeService())
        defer { service.stop() }
        let path = try socketDirectory().appendingPathComponent("control.sock")
        try await service.startLocal(at: path)
        let runner = ControlEnvironment.intakeRunnerToken(for: intake, secret: secret)
        let create = WireCanvasRequest(operation: "create", intake: intake, visual: "pairing")
        guard case .canvas(_, let json)? = await ask(path, token: runner, create), let id = try CanvasJSON.parse(Data(json.utf8))["canvasId"]?.text else { return XCTFail("the intake's runner could not make its canvas") }
        guard case .canvas(_, let again)? = await ask(path, token: runner, create) else { return XCTFail("repeat") }
        XCTAssertEqual(try CanvasJSON.parse(Data(again.utf8))["canvasId"]?.text, id)
        let strangers = [ControlEnvironment.token(for: tab, secret: secret), ControlEnvironment.intakeRunnerToken(for: otherIntake, secret: secret),
                         ControlEnvironment.intakeRunnerToken(for: intake, secret: Data(repeating: 4, count: 32)), "forged-and-never-minted-token"]
        for token in strangers {
            for request in [WireCanvasRequest(operation: "status", canvasId: id), WireCanvasRequest(operation: "read", canvasId: id), WireCanvasRequest(operation: "apply", canvasId: id, json: "{}")] {
                guard case .err(_, let code, _)? = await ask(path, token: token, request) else { return XCTFail("a stranger reached the intake canvas: \(request.operation)") }
                XCTAssertEqual(code, "out_of_scope", "\(token.prefix(16)) \(request.operation)")
            }
        }
    }
    func testARunnerTokenStillAuthenticatesAfterTheWholeServiceIsRebuiltFromTheSameDefaultsDomain() async throws {
        let suite = "CanvasIntakeOwnerTests." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // The first app run mints the secret and hands a runner its token.
        let first = fleet(secret: ControlEnvironment.secret(defaults), canvas: makeService())
        let token = ControlEnvironment.intakeRunnerToken(for: intake, secret: first.controlSecret)
        let tabToken = ControlEnvironment.token(for: tab, secret: first.controlSecret)
        let before = try socketDirectory().appendingPathComponent("control.sock")
        try await first.startLocal(at: before)
        guard case .canvas(_, let json)? = await ask(before, token: token, WireCanvasRequest(operation: "create", intake: intake, visual: "pairing")),
              let id = try CanvasJSON.parse(Data(json.utf8))["canvasId"]?.text else { return XCTFail("first run") }
        first.stop()
        // The app restarts: a new FleetService and a new CanvasControl over the same state, secret read back from the same defaults domain.
        let second = fleet(secret: ControlEnvironment.secret(defaults), canvas: makeService())
        defer { second.stop() }
        XCTAssertEqual(second.controlSecret, ControlEnvironment.secret(defaults)); XCTAssertEqual(second.controlSecret, first.controlSecret, "the secret persisted")
        let after = try socketDirectory().appendingPathComponent("control.sock")
        try await second.startLocal(at: after)
        guard case .canvas(_, let status)? = await ask(after, token: token, WireCanvasRequest(operation: "status", canvasId: id)) else { return XCTFail("the surviving runner lost its identity across the restart") }
        XCTAssertEqual(try CanvasJSON.parse(Data(status.utf8))["owner"]?["intakeId"]?.text, intake.uuidString)
        guard case .canvas(_, let repeated)? = await ask(after, token: token, WireCanvasRequest(operation: "create", intake: intake, visual: "pairing")) else { return XCTFail("create after restart") }
        XCTAssertEqual(try CanvasJSON.parse(Data(repeated.utf8))["canvasId"]?.text, id, "the same canvas")
        for stranger in [ControlEnvironment.intakeRunnerToken(for: otherIntake, secret: second.controlSecret), tabToken, ControlEnvironment.intakeRunnerToken(for: intake, secret: Data(repeating: 9, count: 32))] {
            guard case .err(_, let code, _)? = await ask(after, token: stranger, WireCanvasRequest(operation: "status", canvasId: id)) else { return XCTFail("a stranger reached it after the restart") }
            XCTAssertEqual(code, "out_of_scope")
        }
    }
}
