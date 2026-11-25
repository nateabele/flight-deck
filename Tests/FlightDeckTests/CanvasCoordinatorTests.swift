import XCTest
@testable import FlightDeck

@MainActor
final class CanvasCoordinatorTests: XCTestCase {
    final class Runtime: CanvasEngineRuntime {
        var onBoot: (() throws -> Void)?
        var submitWork: (() async throws -> String)?
        var onReady: (() -> Void)?
        var boots = 0, shown = 0, closed = 0, stopped = 0, submissions = 0, readied = 0
        func boot() async throws { boots += 1; try onBoot?() }
        func afterReady() async { readied += 1; onReady?() }
        func submit(_ command: String) async throws -> String { submissions += 1; return try await submitWork?() ?? "committed" }
        func show() { shown += 1 }; func closeView() { closed += 1 }; func stop() { stopped += 1 }
    }
    func fixture() throws -> (CanvasStorage, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let authority = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "unused", generation: "unused"))
        return (try CanvasStorage(root: root, authority: authority, canRead: { true }, canWrite: { true }), root)
    }
    func testSingleWriterCloseRetainsAndOffscreenDoesNotShow() async throws {
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var made = 0
        let runtime = Runtime()
        var c: CanvasEngineCoordinator!
        c = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in
            made += 1; runtime.onBoot = { try c.replaying(lease) }; return runtime
        }
        c.start(); c.start(); await c.waitForBoot()
        XCTAssertEqual(c.state, .ready); XCTAssertEqual(made, 1); XCTAssertEqual(runtime.shown, 0)
        c.open(); c.closeView(); c.open()
        XCTAssertEqual(made, 1); XCTAssertEqual(runtime.closed, 1); XCTAssertEqual(runtime.shown, 2)
        let reply = try await c.apply("{}")
        XCTAssertEqual(reply, "committed")
    }
    /// The post-replay snapshot is a write. The production runtime's write predicate is the coordinator's own `.ready`, which is only set after boot returns,
    /// so the runtime is told when that has happened: a write attempted during boot is refused, the same write after `afterReady` is allowed.
    func testPostReplayWritesWaitForTheCoordinatorToBeReady() async throws {
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let runtime = Runtime(); var c: CanvasEngineCoordinator!
        var duringBoot: Bool?, afterReady: Bool?
        let canMutate = { c.state == .ready }   // CanvasControl's `canMutate: { owner?.state == .ready }`
        c = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in
            runtime.onBoot = { try c.replaying(lease); duringBoot = canMutate() }
            runtime.onReady = { afterReady = canMutate() }
            return runtime
        }
        c.start(); await c.waitForBoot()
        XCTAssertEqual(duringBoot, false, "the host refuses writes while it is replaying")
        XCTAssertEqual(afterReady, true, "readiness is acknowledged to the runtime after the coordinator is ready")
        XCTAssertEqual(runtime.readied, 1); XCTAssertEqual(c.state, .ready)
    }
    /// The production runtime evaluates one script at a time, and `afterReady` is one (`ready()`). `.ready` is set before it, because the write it may start needs it,
    /// so a command that arrives in that window found the view busy and was refused `engine_not_ready` although the coordinator already said `.ready`.
    func testACommandRightAfterReadyWaitsForReadinessToBeAcknowledgedInsteadOfBeingRefused() async throws {
        final class OneAtATime: CanvasEngineRuntime {
            var onBoot: (() throws -> Void)?, gate: CheckedContinuation<Void, Never>?, evaluating = false
            func boot() async throws { try onBoot?() }
            func afterReady() async { evaluating = true; await withCheckedContinuation { gate = $0 }; evaluating = false }
            func submit(_ command: String) async throws -> String { if evaluating { throw CanvasControlError.notReady }; return "committed" }
            func show() {}; func closeView() {}; func stop() {}
        }
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let runtime = OneAtATime(); var c: CanvasEngineCoordinator!
        c = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in runtime.onBoot = { try c.replaying(lease) }; return runtime }
        c.start()
        while !(c.state == .ready && runtime.evaluating) { await Task.yield() }
        let command = Task { @MainActor in try await c.apply("{}") }
        for _ in 0..<20 { await Task.yield() }
        runtime.gate?.resume(); runtime.gate = nil
        let reply = try await command.value
        XCTAssertEqual(reply, "committed")
    }
    func testAFailedBootIsNeverToldItIsReady() async throws {
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let runtime = Runtime()
        let c = CanvasEngineCoordinator(storage: storage, enabled: { true }) { _ in runtime }
        c.start(); await c.waitForBoot()
        XCTAssertEqual(c.state, .failed); XCTAssertEqual(runtime.readied, 0)
    }
    func testNoReadyFromUnvalidatedBootAndNoRecoveringQueue() async throws {
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let runtime = Runtime()
        let c = CanvasEngineCoordinator(storage: storage, enabled: { true }) { _ in runtime }
        do { _ = try await c.apply("{}"); XCTFail("loading mutation accepted") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "engine_not_ready") }
        await c.waitForBoot()
        XCTAssertEqual(c.state, .failed); XCTAssertEqual(runtime.submissions, 0)
    }
    func testProcessLossRevokesOldCallbacksAndReplaysNewLease() async throws {
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var c: CanvasEngineCoordinator!; var runtimes: [Runtime] = []
        c = CanvasEngineCoordinator(storage: storage, enabled: { true }) { lease in
            let r = Runtime(); r.onBoot = { try c.replaying(lease) }; runtimes.append(r); return r
        }
        c.start(); await c.waitForBoot(); let old = c.lease!
        c.processLost(old); await c.waitForBoot()
        XCTAssertEqual(c.state, .ready); XCTAssertNotEqual(c.lease, old); XCTAssertEqual(runtimes.count, 2)
        XCTAssertThrowsError(try c.check(old)); XCTAssertThrowsError(try c.replaying(old))
        c.processLost(old); XCTAssertEqual(runtimes.count, 2)
    }
    func testDisableRevokesInFlightCompletionAndBlocksCachedProducer() async throws {
        let (storage, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var enabled = true; let r = Runtime(); var c: CanvasEngineCoordinator!
        c = CanvasEngineCoordinator(storage: storage, enabled: { enabled }) { lease in r.onBoot = { try c.replaying(lease) }; return r }
        c.start(); await c.waitForBoot(); let old = c.lease!
        r.submitWork = { enabled = false; c.disable(); return "late" }
        do { _ = try await c.apply("{}"); XCTFail("late reply accepted") } catch {}
        XCTAssertEqual(c.state, .disabled); XCTAssertThrowsError(try c.check(old))
        do { _ = try await c.apply("{}"); XCTFail("disabled write") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "canvas_disabled") }
        XCTAssertEqual(r.submissions, 1)
        XCTAssertEqual(try storage.load(canvasId: "canvas").lastSeq, 0)
        XCTAssertFalse(try storage.export(canvasId: "canvas").isEmpty)
    }
    func testOnlyOneCommandMayBeInFlightWithoutAHiddenQueue() async throws {
        let (storage, root)=try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let r=Runtime();var c:CanvasEngineCoordinator!
        c=CanvasEngineCoordinator(storage:storage,enabled:{true}){lease in r.onBoot={try c.replaying(lease)};return r}
        c.start();await c.waitForBoot()
        var finish:CheckedContinuation<String,Error>?
        r.submitWork={try await withCheckedThrowingContinuation {finish=$0}}
        let first=Task {try await c.apply("{}")}
        for _ in 0..<100 {if finish != nil {break};await Task.yield()}
        XCTAssertNotNil(finish)
        do {_=try await c.apply("{}");XCTFail("second command queued")}
        catch let error as CanvasControlError {XCTAssertEqual(error.code,"engine_not_ready")}
        XCTAssertEqual(r.submissions,1)
        finish?.resume(returning:"committed")
        let value=try await first.value;XCTAssertEqual(value,"committed")
    }

}
