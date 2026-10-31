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
}
