import XCTest
import FleetKit
@testable import FlightDeck

@MainActor
final class CanvasSkillLifecycleTests: XCTestCase {
    private func fixture() throws -> (URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("canvas-lifecycle-" + UUID().uuidString)
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("skill-v1".utf8).write(to: source.appendingPathComponent("SKILL.md"))
        return (root, source, root.appendingPathComponent("account/skills"))
    }
    func testTemporaryLifecycleStartsDisabledAndCanReenableApplicationRemovedFiles() async throws {
        let (root, source, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = CanvasSkillLifecycle(source: source, enabled: false, debugBuild: true, temporaryRoot: root)
        await lifecycle.prepare(skillsRoot: skills)
        let target = skills.appendingPathComponent("flightdeck-canvas/SKILL.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        lifecycle.setEnabled(true); await lifecycle.prepare(skillsRoot: skills)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        lifecycle.setEnabled(false); await lifecycle.prepare(skillsRoot: skills)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        lifecycle.setEnabled(true); await lifecycle.prepare(skillsRoot: skills)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }
    func testDebugCannotWriteEvenToPassedAccountWithoutExplicitTemporaryIsolation() async throws {
        let (root, source, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = CanvasSkillLifecycle(source: source, enabled: true, debugBuild: true)
        await lifecycle.prepare(skillsRoot: skills)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.path))
        let isolated = CanvasSkillLifecycle(source: source, enabled: true, debugBuild: true, temporaryRoot: root.appendingPathComponent("only"))
        await isolated.prepare(skillsRoot: skills)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.path))
    }
    func testStalledEnableCannotOverrideDisableAndLaunchWaitIsBounded() async throws {
        let (root, source, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = CanvasSkillLifecycle(source: source, enabled: true, debugBuild: true, temporaryRoot: root)
        let entered = expectation(description: "off-main worker entered")
        let release = DispatchSemaphore(value: 0)
        lifecycle.beforeReconcile = {
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
        }
        let began = Date()
        await lifecycle.prepare(skillsRoot: skills, timeout: 0.03)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertTrue(lifecycle.status.contains("pending"))
        lifecycle.beforeReconcile = nil
        var deliveredStates: [Bool] = []
        lifecycle.onReconciled = { [weak lifecycle] _, _, _ in deliveredStates.append(lifecycle?.enabled ?? true) }
        lifecycle.setEnabled(false)
        release.signal()
        await lifecycle.prepare(skillsRoot: skills)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.appendingPathComponent("flightdeck-canvas/SKILL.md").path))
        XCTAssertFalse(lifecycle.enabled, "a late enable must not change the native decision")
        XCTAssertFalse(deliveredStates.isEmpty)
        XCTAssertTrue(deliveredStates.allSatisfy { !$0 }, "superseded enable must not refresh tabs")
        XCTAssertEqual(lifecycle.status, "")
    }
    func testRestartedLifecycleRefreshesManagedSourceAndPreservesUserDeletion() async throws {
        let (root, source, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = CanvasSkillLifecycle(source: source, enabled: true, temporaryRoot: root)
        await initial.prepare(skillsRoot: skills)
        let target = skills.appendingPathComponent("flightdeck-canvas/SKILL.md")
        try Data("skill-v2".utf8).write(to: source.appendingPathComponent("SKILL.md"))
        let restored = CanvasSkillLifecycle(source: source, enabled: true, temporaryRoot: root)
        var refreshed = false
        restored.onReconciled = { _, changed, _ in refreshed = changed }
        await restored.prepare(skillsRoot: skills)
        XCTAssertTrue(refreshed)
        XCTAssertEqual(try String(contentsOf: target), "skill-v2")
        try FileManager.default.removeItem(at: target.deletingLastPathComponent())
        let next = CanvasSkillLifecycle(source: source, enabled: true, temporaryRoot: root)
        await next.prepare(skillsRoot: skills)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
    func testClaudeRefreshUsesExistingSafeSchedulerAndKeepsAlreadyStaleTabs() throws {
        let (root, _, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.appIsActive = { true }
        let first = store.newSession(in: root).id
        let second = store.newSession(in: root).id
        store.armPluginReload(pluginChanged: true, adopted: [first])
        store.applyRegistryForTesting([first: SessionStatus(activity: .idle), second: SessionStatus(activity: .idle)])
        store.canvasSkillsReconciled(skillsRoot: ClaudePluginLocation.materializedDirectory.appendingPathComponent("skills"), changed: true, isCurrent: { true })
        store.selectedSessionID = first
        XCTAssertEqual(store.pluginReloadsDue(), [first])
        store.selectedSessionID = second
        XCTAssertEqual(store.pluginReloadsDue(), [second])
        XCTAssertFalse(store.hasCodexStackForTesting, "refresh must not create an account daemon")
    }
    func testNativeDisableDoesNotWaitForFilesystemCleanup() async throws {
        let (root, source, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = CanvasSkillLifecycle(source: source, enabled: true, temporaryRoot: root)
        await lifecycle.prepare(skillsRoot: skills)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        lifecycle.beforeReconcile = { _ = release.wait(timeout: .now() + 3) }
        var enabled = true
        let control = CanvasControl(root: root.appendingPathComponent("history"), resources: root,
                                    enabled: { enabled }, ownerProject: { _ in nil })
        control.onEnablementChanged = { lifecycle.setEnabled($0) }
        // No Settings toggle any more; `enabled` going false is how a reset run turns Canvas off.
        enabled = false
        control.refreshEnablement()
        XCTAssertFalse(control.isEnabled)
        XCTAssertTrue(lifecycle.status.contains("pending"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: skills.appendingPathComponent("flightdeck-canvas/SKILL.md").path),
                      "cached skill bytes may still exist during slow cleanup")
        do {
            _ = try await control.request(.init(operation: "apply", canvasId: "cached", json: "{}"),
                                          caller: .human, scope: .full)
            XCTFail("cached skill must not bypass native disable")
        } catch let error as CanvasControlError { XCTAssertEqual(error.code, "canvas_disabled") }
        lifecycle.beforeReconcile = nil
        release.signal()
        await lifecycle.prepare(skillsRoot: skills)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.appendingPathComponent("flightdeck-canvas/SKILL.md").path))
    }
    func testBundledCanonicalPackageIsSeparateAndDeliversItsReferences() async throws {
        let (root, _, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = Bundle(for: Self.self)
        let source = try XCTUnwrap(CanvasSkill.bundledSource(bundle))
        let plugin = try XCTUnwrap(ClaudePluginLocation.directory(bundle: bundle))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plugin.appendingPathComponent("skills/flightdeck-canvas").path))
        let lifecycle = CanvasSkillLifecycle(source: source, enabled: true, temporaryRoot: root)
        await lifecycle.prepare(skillsRoot: skills)
        for path in ["SKILL.md", "references/commands.md"] {
            XCTAssertEqual(try Data(contentsOf: skills.appendingPathComponent("flightdeck-canvas/" + path)),
                           try Data(contentsOf: source.appendingPathComponent(path)))
        }
    }

    private final class HandshakeGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }
    func testDeferredEnableRefreshIsRevokedButCurrentDisableRefreshStillRuns() async throws {
        let (root, source, skills) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = CanvasSkillLifecycle(source: source, enabled: true, temporaryRoot: root)
        var delivered: CanvasSkillLifecycle.Reconciliation?
        lifecycle.onReconciled = { _, _, context in delivered = context }
        await lifecycle.prepare(skillsRoot: skills)
        let enabled = try XCTUnwrap(delivered)
        let transport = Transport(), rpc = CodexRPC(transport: transport)
        let gate = HandshakeGate()
        let handshake = Task<Void, Error> { await gate.wait() }
        let waiting = expectation(description: "enabled refresh awaiting the same account handshake")
        let oldRefresh = Task { @MainActor in
            await SessionStore.refreshCanvasSkillsAfterHandshake({
                waiting.fulfill()
                try await handshake.value
            }, isCurrent: enabled.isCurrent) {
                _ = await CanvasSkillRefresh.codex(rpc: rpc, shared: true, cwds: ["/live/account"])
            }
        }
        await fulfillment(of: [waiting], timeout: 2)
        let cleanupEntered = expectation(description: "current disable cleanup held pending")
        let cleanup = DispatchSemaphore(value: 0)
        defer { cleanup.signal(); gate.release() }
        lifecycle.beforeReconcile = { cleanupEntered.fulfill(); _ = cleanup.wait(timeout: .now() + 5) }
        lifecycle.setEnabled(false)
        await fulfillment(of: [cleanupEntered], timeout: 2)
        XCTAssertFalse(enabled.isCurrent())
        XCTAssertTrue(FileManager.default.fileExists(atPath: skills.appendingPathComponent("flightdeck-canvas/SKILL.md").path))
        gate.release()
        await oldRefresh.value
        XCTAssertTrue(transport.messages.isEmpty, "old enable cannot refresh cached bytes after disable while the same handshake/stack survives")
        lifecycle.beforeReconcile = nil
        cleanup.signal()
        await lifecycle.prepare(skillsRoot: skills)
        let disabled = try XCTUnwrap(delivered)
        XCTAssertTrue(disabled.isCurrent())
        XCTAssertFalse(lifecycle.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.appendingPathComponent("flightdeck-canvas/SKILL.md").path))
        await SessionStore.refreshCanvasSkillsAfterHandshake({ try await handshake.value }, isCurrent: disabled.isCurrent) {
            _ = await CanvasSkillRefresh.codex(rpc: rpc, shared: true, cwds: ["/live/account"])
        }
        XCTAssertEqual(transport.messages.count, 1, "the current DISABLE generation must refresh removals")
        XCTAssertEqual(transport.messages.last?["method"] as? String, "skills/list")
        let params = try XCTUnwrap(transport.messages.last?["params"] as? [String: Any])
        XCTAssertEqual(params["forceReload"] as? Bool, true)
    }

    final class Transport: CodexTransport {
        var onLine: ((String) -> Void)?
        var messages: [[String: Any]] = []
        var answer = true
        func send(_ line: String) {
            let body = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            messages.append(body)
            if answer { onLine?("{\"id\":\(body["id"]!),\"result\":{\"data\":[]}}") }
        }
    }
    func testCodexRefreshUsesSameRPCAccountLiveCwdsAndNoTurnOrRestart() async throws {
        let transport = Transport()
        let live = CodexRPC(transport: transport)
        let refreshed = await CanvasSkillRefresh.codex(rpc: live, shared: true, cwds: ["/live/b", "/live/a", "/live/b"])
        XCTAssertTrue(refreshed)
        XCTAssertEqual(transport.messages.count, 1)
        XCTAssertEqual(transport.messages[0]["method"] as? String, "skills/list")
        let params = try XCTUnwrap(transport.messages[0]["params"] as? [String: Any])
        XCTAssertEqual(params["forceReload"] as? Bool, true)
        XCTAssertEqual(params["cwds"] as? [String], ["/live/a", "/live/b"])
        let legacy = await CanvasSkillRefresh.codex(rpc: live, shared: false, cwds: ["/live/a"])
        XCTAssertFalse(legacy)
        XCTAssertEqual(transport.messages.count, 1)
    }
    func testCodexRefreshTimeoutRetiresPendingRPCWithoutHanging() async throws {
        let transport = Transport(); transport.answer = false
        let rpc = CodexRPC(transport: transport)
        let refreshed = await CanvasSkillRefresh.codex(rpc: rpc, shared: true, cwds: ["/live/a"], timeout: 0.02)
        XCTAssertFalse(refreshed)
        XCTAssertEqual(rpc.pendingCount, 0)
        XCTAssertEqual(transport.messages.count, 1)
    }
}
