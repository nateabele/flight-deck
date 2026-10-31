import XCTest
import FleetKit
@testable import FlightDeck

// Task 10: a canvas an intake owns. Runner tokens here are FIXTURES: Planning v2 (P1) makes the real ones, and nothing
// below shows that P1's tokens reach the socket, only that a token the app registers verifies as `.intakeRunner`.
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
        return try XCTUnwrap(reply["canvasId"]?.text)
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
    func testRunnerTokensVerifyAsIntakeRunnersAndNothingElseDoes() {
        let tokens = IntakeRunnerTokens(), secret = Data(repeating: 7, count: 32)
        let good = "runner-token-for-intake-one"
        XCTAssertTrue(tokens.register(good, for: intake))
        for weak in ["short", String(repeating: "a", count: 300), "has space in it 12345678", "contains#codex-thread=x12345"] { XCTAssertFalse(tokens.register(weak, for: intake), weak) }
        XCTAssertEqual(ControlScope.caller(token: good, secret: secret, runnerTokens: tokens), .intakeRunner(intake))
        XCTAssertEqual(ControlScope.caller(token: nil, secret: secret, runnerTokens: tokens), .human)
        XCTAssertEqual(ControlScope.caller(token: "forged-token-never-registered", secret: secret, runnerTokens: tokens), .invalid)
        XCTAssertEqual(ControlScope.caller(token: good, secret: secret), .invalid, "with no registry a runner token resolves to nothing")
        let tabToken = ControlEnvironment.token(for: tab, secret: secret)
        XCTAssertEqual(ControlScope.caller(token: tabToken, secret: secret, runnerTokens: tokens), .session(tab), "a tab token still verifies as a tab")
        tokens.revoke(good)
        XCTAssertEqual(ControlScope.caller(token: good, secret: secret, runnerTokens: tokens), .invalid)
        tokens.register(good, for: intake); tokens.revoke(intake: intake)
        XCTAssertEqual(ControlScope.caller(token: good, secret: secret, runnerTokens: tokens), .invalid)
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
    static let plan = #"{"checkpointId":"pairing-r1","treeHash":"\#(String(repeating: "a", count: 64))","entry":"home@phone.html","html":[{"path":"home@phone.html","html":"<p>home</p>"},{"path":"settings@phone.html","html":"<p>settings</p>"}],"assets":[],"checkpointJson":"{\"format\":\"flightdeck-checkpoint-export\",\"checkpointId\":\"pairing-r1\",\"screens\":[{\"id\":\"home\",\"label\":\"Home\"},{\"id\":\"settings\",\"label\":\"Settings\"}],\"viewports\":[{\"id\":\"phone\",\"profile\":\"p\",\"width\":390,\"height\":844}],\"defaultScreen\":\"home\",\"defaultViewport\":\"phone\",\"pages\":{\"home@phone\":\"home@phone.html\",\"settings@phone\":\"settings@phone.html\"},\"entry\":\"home@phone.html\",\"hashes\":{\"treeHash\":\"\#(String(repeating: "a", count: 64))\",\"files\":{}}}"}"#
    func exportRequest(_ id: String, out: URL, checkpoint: String = "pairing-r1") -> WireCanvasRequest { .init(operation: "export-checkpoint", canvasId: id, checkpointId: checkpoint, out: out.path) }
    func testExportCheckpointWritesOnlyThePlanInsideOutAndAnswersEntryFilesCheckpointAndTree() async throws {
        // The engine answers for the checkpoint it was asked about.
        let service = makeService(configure: { $0.handler = { command in
            let asked = (try? CanvasJSON.parse(Data(command.utf8)))?["checkpointId"]?.text ?? "pairing-r1"
            return Self.plan.replacingOccurrences(of: "pairing-r1", with: asked)
        } })
        let id = try await canvasID(service)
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
    func testExportRefusalsFromTheEngineReachTheCaller() async throws {
        for code in ["version_missing", "checkpoint_missing", "export_too_large", "render_refused"] {
            let service = makeService(configure: { $0.handler = { _ in throw CanvasControlError(code: code, message: "engine said \(code)") } })
            let id = try await canvasID(service)
            try await service.coordinator(forTesting: id)?.waitForBoot()
            let out = root.appendingPathComponent("o-" + code)
            await refused(code) { try await service.appRequest(self.exportRequest(id, out: out)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "\(code): a refused export left files")
        }
    }
    func testEngineNotReadyDuringReviewIsRefusedWithNothingQueued() async throws {
        let service = makeService(configure: { $0.hold = true; $0.handler = { _ in Self.plan } })
        let id = try await canvasID(service)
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
        let service = makeService(configure: { $0.handler = { _ in Self.plan } }), renderer = Renderer()
        service.snapshotRenderer = renderer
        let id = try await canvasID(service)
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
        XCTAssertEqual(runtimes.last?.commands.count, 1, "an immutable checkpoint is exported once")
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

    // MARK: over the real local control socket (fixture tokens, see the class comment)
    func testARunnerTokenReachesItsCanvasOverTheLocalSocketAndNothingElseDoes() async throws {
        let socketDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: socketDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: socketDir) }
        let store = SessionStore(provider: StubProvider(), persistence: nil), harness = FleetTestHarness(store: store)
        defer { harness.service.stop() }
        harness.service.canvas = makeService(); harness.service.scopeLevel = { .ownSession }
        let runnerToken = "runner-token-fixture-intake-one"
        XCTAssertTrue(harness.service.intakeRunnerTokens.register(runnerToken, for: intake))
        let path = socketDir.appendingPathComponent("control.sock")
        try await harness.service.startLocal(at: path)
        func ask(_ token: String, _ request: WireCanvasRequest) async -> ServerFrame? {
            let client = FleetClient(localCaller: token), done = expectation(description: "reply \(token.prefix(6))")
            var reply: ServerFrame?
            client.onReady = { _ = client.send(.canvas(request)) }
            client.onFrame = { frame in switch frame { case .canvas, .err: reply = frame; done.fulfill(); default: break } }
            client.connect(toLocal: path.path, lastSeq: 0)
            await fulfillment(of: [done], timeout: 5); client.disconnect()
            return reply
        }
        let create = WireCanvasRequest(operation: "create", intake: intake, visual: "pairing")
        guard case .canvas(_, let json)? = await ask(runnerToken, create), let id = try CanvasJSON.parse(Data(json.utf8))["canvasId"]?.text else { return XCTFail("the intake's runner could not make its canvas") }
        guard case .canvas(_, let again)? = await ask(runnerToken, create) else { return XCTFail("repeat") }
        XCTAssertEqual(try CanvasJSON.parse(Data(again.utf8))["canvasId"]?.text, id)
        let tabToken = ControlEnvironment.token(for: tab, secret: harness.service.controlSecret)
        for token in [tabToken, "forged-and-never-registered-token"] {
            for request in [create, WireCanvasRequest(operation: "status", canvasId: id), WireCanvasRequest(operation: "read", canvasId: id)] {
                guard case .err(_, let code, _)? = await ask(token, request) else { return XCTFail("a stranger reached the intake canvas: \(request.operation)") }
                XCTAssertEqual(code, "out_of_scope")
            }
        }
        harness.service.intakeRunnerTokens.revoke(runnerToken)
        guard case .err(_, let revoked, _)? = await ask(runnerToken, WireCanvasRequest(operation: "status", canvasId: id)) else { return XCTFail("a revoked token still worked") }
        XCTAssertEqual(revoked, "out_of_scope")
    }
}
