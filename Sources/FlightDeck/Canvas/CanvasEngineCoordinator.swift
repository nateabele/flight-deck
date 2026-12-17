import Foundation

struct CanvasControlError: Error, CustomStringConvertible {
    let code: String
    let message: String
    var description: String { "\(code): \(message)" }
    static let notReady = Self(code: "engine_not_ready", message: "Canvas is loading or replaying. Retry the same event ID after ready; no mutation was queued.")
}

/// Transport bounds for the stream envelope. Shared by the command validator and the coordinator.
enum CanvasStreamLimits { static let maxEnvelope = 40 * 1024 }

@MainActor protocol CanvasEngineRuntime: AnyObject {
    var information: String? { get }
    var isVisible: Bool { get }
    func boot() async throws
    func submit(_ command: String) async throws -> String
    func stream(_ envelope: String) async throws -> String
    /// Native has marked this runtime ready, so it takes writes now: the shell may begin work that needs them (a post-replay snapshot). Best effort.
    func afterReady() async
    func show()
    func closeView()
    func stop()
}

extension CanvasEngineRuntime {
    var information: String? { nil }; var isVisible: Bool { false }
    func stream(_ envelope: String) async throws -> String { throw CanvasControlError.notReady }
    func afterReady() async {}
}

// Owns native lifetime only. The runtime's boot returns only after TS has validated replay.
@MainActor final class CanvasEngineCoordinator {
    enum State: String { case stopped, loading, replaying, ready, failed, disabled }
    private(set) var state: State = .stopped
    private(set) var lease: CanvasEngineLease?
    private(set) var runtime: CanvasEngineRuntime?
    private(set) var failure: String?
    private var busy = false
    private var bootTask: Task<Void, Never>?
    var enabled: () -> Bool
    let storage: CanvasStorage
    let makeRuntime: (CanvasEngineLease) throws -> CanvasEngineRuntime
    init(storage: CanvasStorage, enabled: @escaping () -> Bool, makeRuntime: @escaping (CanvasEngineLease) throws -> CanvasEngineRuntime) {
        self.storage = storage; self.enabled = enabled; self.makeRuntime = makeRuntime
        if !enabled() { state = .disabled }
    }
    func check(_ captured: CanvasEngineLease) throws {
        guard enabled(), state != .disabled, lease == captured else { throw CanvasControlError(code: "revoked_engine", message: "Canvas engine authority was revoked.") }
    }
    func replaying(_ captured: CanvasEngineLease) throws {
        try check(captured)
        guard state == .loading else { throw CanvasControlError.notReady }
        state = .replaying
    }
    func start() {
        guard enabled() else { disable(); return }
        guard state == .stopped || state == .disabled || state == .failed else { return }
        if runtime != nil || lease != nil { revoke() }
        let issued = CanvasEngineLease(instanceId: UUID().uuidString, generation: UUID().uuidString)
        lease = issued; storage.replaceLease(issued); state = .loading; failure = nil
        do { runtime = try makeRuntime(issued) }
        catch { revoke(); state = .failed; failure = String(describing: error); return }
        let engine = runtime!
        bootTask = Task { [weak self] in
            do {
                try await engine.boot()
                guard let self else { return }; try self.check(issued)
                guard self.state == .replaying else { throw CanvasControlError.notReady }
                self.state = .ready
                await engine.afterReady()
            } catch {
                guard let self, self.lease == issued else { return }
                self.revoke(); self.state = .failed; self.failure = String(describing: error)
            }
        }
    }
    func waitForBoot() async { await bootTask?.value }
    /// `.ready` is set before `afterReady` (the write it may start needs `.ready`), and the runtime evaluates one script at a time, so a command that
    /// arrives while readiness is still being acknowledged would find the view busy and be refused although the state says ready. Wait for the acknowledgement.
    private func settled() async { if state == .ready, let boot = bootTask { await boot.value } }
    func apply(_ command: String) async throws -> String {
        guard enabled() else { disable(); throw CanvasControlError(code: "canvas_disabled", message: "Canvas is off in this run (-FlightDeckResetState).") }
        await settled()
        if state == .stopped || state == .disabled || state == .failed { start() }
        guard state == .ready, !busy, let engine = runtime, let captured = lease else { throw CanvasControlError.notReady }
        guard command.utf8.count <= 1024 * 1024 else { throw CanvasControlError(code: "input_limit", message: "Canvas command exceeds 1 MiB.") }
        busy = true
        defer { if lease == captured { busy = false } }
        let reply = try await engine.submit(command)
        try check(captured)
        guard state == .ready else { throw CanvasControlError.notReady }
        return reply
    }
    /// One bounded stream envelope. Same readiness, lease and one-at-a-time rules as `apply`;
    /// the TS engine owns framing and commits each record separately.
    func stream(_ envelope: String) async throws -> String {
        guard enabled() else { disable(); throw CanvasControlError(code: "canvas_disabled", message: "Canvas is off in this run (-FlightDeckResetState).") }
        await settled()
        if state == .stopped || state == .disabled || state == .failed { start() }
        guard state == .ready, !busy, let engine = runtime, let captured = lease else { throw CanvasControlError.notReady }
        guard envelope.utf8.count <= CanvasStreamLimits.maxEnvelope else { throw CanvasControlError(code: "input_limit", message: "Canvas stream envelope is too large.") }
        busy = true
        defer { if lease == captured { busy = false } }
        let reply = try await engine.stream(envelope)
        try check(captured)
        guard state == .ready else { throw CanvasControlError.notReady }
        return reply
    }
    func open() { start(); runtime?.show() }
    func closeView() { runtime?.closeView() }
    func processLost(_ captured: CanvasEngineLease) {
        guard lease == captured else { return }
        let reopen = runtime?.isVisible == true
        revoke(); state = enabled() ? .stopped : .disabled
        if enabled() { start(); if reopen { runtime?.show() } }
    }
    func disable() { revoke(); state = .disabled }
    private func revoke() {
        // Rotate storage authority before stopping WebKit: callbacks already in transit lose standing.
        lease = nil; storage.replaceLease(.init(instanceId: UUID().uuidString, generation: UUID().uuidString))
        bootTask?.cancel(); bootTask = nil; runtime?.stop(); runtime = nil; busy = false
    }
}
