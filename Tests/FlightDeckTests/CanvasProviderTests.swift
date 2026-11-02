import XCTest
import FleetKit
@testable import FlightDeck

// The v2 provider seam: default off, legacy untouched, and every way the engine can be unavailable falls back instead of failing.
@MainActor
final class CanvasProviderTests: XCTestCase {
    final class Backend: CanvasProviderBackend {
        var requests: [WireCanvasRequest] = []
        var reply: (WireCanvasRequest) throws -> String = { _ in #"{"canvasId":"c1","documentId":"d1","state":"ready","owner":{"kind":"intake"}}"# }
        func request(_ request: WireCanvasRequest) async throws -> String { requests.append(request); return try reply(request) }
    }
    let intake = UUID()
    func testTheSwitchIsOffByDefaultAndWhileOffNothingIsEverAskedOfTheEngine() async {
        let name = "CanvasProviderTests." + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(CanvasPreferences.isCompsProviderOn(defaults), "default off")
        defaults.set(true, forKey: CanvasPreferences.enabledKey)
        XCTAssertFalse(CanvasPreferences.isCompsProviderOn(defaults), "Canvas on for agents does not switch comps on")
        let backend = Backend()
        let provider = CanvasProvider(backend: backend, rolloutOn: { CanvasPreferences.isCompsProviderOn(defaults) }, canvasEnabled: { CanvasPreferences.isEnabled(defaults) })
        let outcome = await provider.canvas(intake: intake, visual: "pairing")
        XCTAssertEqual(outcome, .legacy(reason: .rolloutOff)); XCTAssertEqual(backend.requests.count, 0, "legacy behavior: no canvas was created")
        defaults.set(true, forKey: CanvasPreferences.compsProviderKey)
        let on = await provider.canvas(intake: intake, visual: "pairing")
        XCTAssertEqual(on, .canvas(canvasID: "c1", documentID: "d1"))
        XCTAssertEqual(backend.requests.count, 1)
        XCTAssertEqual(backend.requests[0].operation, "create"); XCTAssertEqual(backend.requests[0].intake, intake); XCTAssertEqual(backend.requests[0].visual, "pairing"); XCTAssertNil(backend.requests[0].session)
    }
    func testEveryUnavailableEngineFallsBackToTheLegacyProvider() async {
        let cases: [(String, CanvasProviderOutcome.Reason)] = [("canvas_disabled", .canvasDisabled), ("engine_not_ready", .engineNotReady), ("version_missing", .versionMissing), ("out_of_scope", .refused), ("whatever", .refused)]
        for (code, reason) in cases {
            let backend = Backend(); backend.reply = { _ in throw CanvasControlError(code: code, message: "no") }
            let outcome = await CanvasProvider(backend: backend, rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
            XCTAssertEqual(outcome, .legacy(reason: reason), code)
        }
        let backend = Backend(); backend.reply = { _ in throw CanvasStorageError.authority }
        let refused = await CanvasProvider(backend: backend, rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(refused, .legacy(reason: .refused))
        let malformed = Backend(); malformed.reply = { _ in "{}" }
        let bad = await CanvasProvider(backend: malformed, rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(bad, .legacy(reason: .refused))
        let disabled = Backend(); disabled.reply = { _ in #"{"canvasId":"c","documentId":"d","state":"disabled"}"# }
        let off = await CanvasProvider(backend: disabled, rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(off, .legacy(reason: .canvasDisabled))
        let absent = await CanvasProvider(backend: nil, rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(absent, .legacy(reason: .appAbsent))
        let notEnabled = await CanvasProvider(backend: Backend(), rolloutOn: { true }, canvasEnabled: { false }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(notEnabled, .legacy(reason: .canvasDisabled))
        XCTAssertEqual(CanvasProvider.appAbsent, "open Flight Deck to make comps")
    }
    func testAnArtifactIsReadFromTheEnginesCheckpointListAndRefusesAnInconsistentOne() async throws {
        let backend = Backend()
        backend.reply = { request in
            XCTAssertEqual(request.operation, "apply"); XCTAssertEqual(request.json, #"{"kind":"checkpoint.list"}"#)
            return #"{"revision":"r","branchId":"branch-2","checkpoints":[{"id":"pairing-r1","branchId":"main","screens":[{"id":"home","label":"H"}],"viewports":[{"id":"phone","profile":"p","width":1,"height":1}]},{"id":"pairing-r2","branchId":"branch-2","screens":[{"id":"home","label":"H"},{"id":"settings","label":"S"}],"viewports":[{"id":"phone"}]}]}"#
        }
        let provider = CanvasProvider(backend: backend, rolloutOn: { true }, canvasEnabled: { true })
        let artifact = try await provider.artifact(canvasID: "c", documentID: "d", checkpointID: "pairing-r2", createdBy: "round", intake: intake, visual: "pairing", revision: 2)
        XCTAssertEqual(artifact, CanvasArtifact(canvasID: "c", documentID: "d", branchID: "branch-2", checkpointID: "pairing-r2", screens: ["home", "settings"], viewports: ["phone"], createdBy: "round", intakeID: intake, visualID: "pairing", revision: 2))
        do { _ = try await provider.artifact(canvasID: "c", documentID: "d", checkpointID: "pairing-r3", createdBy: "round", intake: intake, visual: "pairing", revision: 3); XCTFail("unknown checkpoint") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "checkpoint_missing") }
        do { _ = try await provider.artifact(canvasID: "c", documentID: "d", checkpointID: "pairing-r2", createdBy: "robot", intake: intake, visual: "pairing", revision: 2); XCTFail("bad author") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "artifact_invalid") }
        do { _ = try await CanvasProvider(backend: nil).artifact(canvasID: "c", documentID: "d", checkpointID: "x", createdBy: "you", intake: intake, visual: "v", revision: 1); XCTFail("no app") }
        catch let error as CanvasControlError { XCTAssertEqual(error.message, "open Flight Deck to make comps") }
    }

    // MARK: fix round F8: only a ready engine is a usable provider
    func testF8AFailedEngineIsNotACanvasAndFallsBack() async {
        for state in ["failed", "stopped", "disabled", "surprise"] {
            let backend = Backend(); backend.reply = { _ in #"{"canvasId":"c","documentId":"d","state":"\#(state)","failure":"resources missing"}"# }
            let outcome = await CanvasProvider(backend: backend, readiness: .init(attempts: 2, interval: 0), rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
            guard case .legacy = outcome else { XCTFail("\(state) was taken as a usable canvas: \(outcome)"); continue }
        }
        let backend = Backend(); backend.reply = { _ in #"{"canvasId":"c","documentId":"d","state":"failed"}"# }
        let failed = await CanvasProvider(backend: backend, readiness: .init(attempts: 2, interval: 0), rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(failed, .legacy(reason: .engineFailed))
    }
    func testF8ALoadingEngineIsWaitedForAndOneThatNeverGetsReadyFallsBack() async {
        var statuses = ["loading", "replaying", "ready"]
        let backend = Backend()
        backend.reply = { request in
            if request.operation == "create" { return #"{"canvasId":"c","documentId":"d","state":"loading"}"# }
            XCTAssertEqual(request.operation, "status"); XCTAssertEqual(request.canvasId, "c")
            return #"{"canvasId":"c","state":"\#(statuses.isEmpty ? "ready" : statuses.removeFirst())"}"#
        }
        let waited = await CanvasProvider(backend: backend, readiness: .init(attempts: 5, interval: 0), rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(waited, .canvas(canvasID: "c", documentID: "d"))
        let stuck = Backend()
        stuck.reply = { request in request.operation == "create" ? #"{"canvasId":"c","documentId":"d","state":"replaying"}"# : #"{"state":"replaying"}"# }
        let timedOut = await CanvasProvider(backend: stuck, readiness: .init(attempts: 3, interval: 0), rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(timedOut, .legacy(reason: .engineNotReady))
        XCTAssertEqual(stuck.requests.filter { $0.operation == "status" }.count, 3, "bounded polling")
        let dies = Backend()
        dies.reply = { request in request.operation == "create" ? #"{"canvasId":"c","documentId":"d","state":"loading"}"# : #"{"state":"failed","failure":"boot failed"}"# }
        let failed = await CanvasProvider(backend: dies, readiness: .init(attempts: 3, interval: 0), rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "v")
        XCTAssertEqual(failed, .legacy(reason: .engineFailed))
    }
    final class Runtime: CanvasEngineRuntime {
        let replay: () throws -> Void; var failure: Error?; var hold = false; var gate: CheckedContinuation<Void, Never>?
        init(_ replay: @escaping () throws -> Void) { self.replay = replay }
        func boot() async throws { if let failure { throw failure }; if hold { await withCheckedContinuation { gate = $0 } }; try replay() }
        func submit(_ command: String) async throws -> String { "{}" }
        func show() {}; func closeView() {}; func stop() {}
    }
    /// The real `CanvasControl`: create returns metadata for a failed engine instead of throwing, which is the path a missing resource takes.
    func testF8ARealCanvasControlWhoseEngineCannotStartFallsBackAndAReadyOneIsUsed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-provider-" + UUID().uuidString), project = UUID()
        defer { try? FileManager.default.removeItem(at: root) }
        func control(_ make: @escaping (@escaping () throws -> Void) -> Runtime?) -> CanvasControl {
            let service = CanvasControl(root: root, resources: root, enabled: { true }, ownerProject: { _ in nil })
            service.intakeProject = { [intake] in $0 == intake ? project : nil }
            service.runtimeFactory = { _, _, _, replay, _ in
                guard let runtime = make(replay) else { throw CanvasControlError(code: "resource_missing", message: "kit bytes are missing") }
                return runtime
            }
            return service
        }
        let provider = { (service: CanvasControl) in CanvasProvider(backend: service, readiness: .init(attempts: 20, interval: 0.01), rolloutOn: { true }, canvasEnabled: { true }) }
        // 1. Resources missing: the runtime cannot even be made.
        let missing = control { _ in nil }
        let a = await provider(missing).canvas(intake: intake, visual: "a")
        XCTAssertEqual(a, .legacy(reason: .engineFailed))
        // 2. The runtime is made and its boot fails.
        let dying = control { replay in let r = Runtime(replay); r.failure = CanvasControlError(code: "engine_timeout", message: "shell did not load"); return r }
        let b = await provider(dying).canvas(intake: intake, visual: "b")
        XCTAssertEqual(b, .legacy(reason: .engineFailed))
        // 3. The runtime boots slowly: not usable until ready, and the legacy provider is used when it does not get there in time.
        var slow: Runtime?
        let loading = control { replay in let r = Runtime(replay); r.hold = true; slow = r; return r }
        let c = await CanvasProvider(backend: loading, readiness: .init(attempts: 3, interval: 0.01), rolloutOn: { true }, canvasEnabled: { true }).canvas(intake: intake, visual: "c")
        XCTAssertEqual(c, .legacy(reason: .engineNotReady))
        for _ in 0..<500 where slow?.gate == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        slow?.gate?.resume()
        let again = await provider(loading).canvas(intake: intake, visual: "c")
        guard case .canvas = again else { return XCTFail("a ready engine was not used: \(again)") }
        // 4. A healthy engine.
        let healthy = control { replay in Runtime(replay) }
        let d = await provider(healthy).canvas(intake: intake, visual: "d")
        guard case .canvas = d else { return XCTFail("a healthy engine was refused: \(d)") }
    }
}
