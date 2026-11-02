import Foundation

// Native consent before project code runs. The agent's `confirm: true` only names what it wants; the user
// decides here. The decision belongs to one canvas and one pinned, immutable bundle (its hash), never to a
// path, and it is made BEFORE the adapter view exists, so not even the entry page loads while it is pending.
//
// Answering never starts anything: an Allow only records consent. The agent selects again, and that selection
// finds the consent. An answer that arrives after the situation changed (Canvas disabled, canvas disposed,
// engine lease replaced, project or originating tab changed, the prompt expired or was torn down) is discarded
// and records nothing.

/// The user-facing question. Production shows a native alert; tests inject a double. Nothing here shows UI.
@MainActor protocol CanvasAdapterPrompting: AnyObject {
    func confirm(project: String, buildDir: String, bundleHash: String) async -> Bool
}

protocol CanvasAdapterConsentStoring {
    func isAllowed(canvasId: String, bundleHash: String) -> Bool
    func allow(canvasId: String, bundleHash: String) throws
}

/// Consent as a small file inside the canvas's own folder: `{"v":1,"allowed":[hash, ...]}`. Only hashes are kept.
struct CanvasAdapterConsentFile: CanvasAdapterConsentStoring {
    static let maxEntries = 64
    let root: URL
    private func file(_ canvasId: String) -> URL { root.appendingPathComponent(canvasId).appendingPathComponent("adapter-consent.json") }
    private func read(_ canvasId: String) -> [String] {
        guard let data = try? Data(contentsOf: file(canvasId)), let json = try? CanvasJSON.parse(data, maxBytes: 64 * 1024), json["v"]?.integer == 1,
              let list = json["allowed"]?.list else { return [] }
        return list.compactMap(\.text).filter(CanvasBlobStore.validHash)
    }
    func isAllowed(canvasId: String, bundleHash: String) -> Bool { read(canvasId).contains(bundleHash) }
    func allow(canvasId: String, bundleHash: String) throws {
        guard CanvasBlobStore.validHash(bundleHash) else { throw CanvasControlError(code: "adapter_consent", message: "Consent needs a bundle hash.") }
        var allowed = read(canvasId)
        if allowed.contains(bundleHash) { return }
        allowed.append(bundleHash); if allowed.count > Self.maxEntries { allowed.removeFirst(allowed.count - Self.maxEntries) }
        let directory = file(canvasId).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let body = CanvasJSON.object([("v", .number(1)), ("allowed", .array(allowed.map(CanvasJSON.string)))]).data
        // No data-protection class: on macOS 26 a file written with `completeFileProtectionUnlessOpen` is created without error and then refuses every read
        // (EPERM), so an Allow was recorded and never found again. The folder is 0700 and the file 0600 below.
        try body.write(to: file(canvasId), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(canvasId).path)
    }
}

@MainActor final class CanvasAdapterConsentGate {
    enum Decision: Equatable { case allowed, pending, denied }
    private struct Pending { let generation: Int; let context: String; let bundleHash: String; var expired = false }
    private let canvasId: String
    private let store: CanvasAdapterConsentStoring
    private weak var prompter: CanvasAdapterPrompting?
    private let projectName: () -> String
    private let context: () throws -> String
    private let timeout: TimeInterval
    private var generation = 0
    private var pending: [String: Pending] = [:]
    private var inFlight: [String: Int] = [:]
    private var denied = Set<String>()
    private(set) var recorded = 0
    private(set) var discarded = 0
    /// `context` returns a token naming the situation the answer must still match (canvas, project, originating
    /// tab, engine lease) and throws when Canvas is disabled or the lease is revoked.
    init(canvasId: String, store: CanvasAdapterConsentStoring, prompter: CanvasAdapterPrompting?, projectName: @escaping () -> String, context: @escaping () throws -> String, timeout: TimeInterval = 300) {
        self.canvasId = canvasId; self.store = store; self.prompter = prompter; self.projectName = projectName; self.context = context; self.timeout = timeout
    }
    var pendingCount: Int { pending.count }
    /// Called before anything of the build runs. `.allowed` only for a recorded decision on exactly this hash.
    func decide(buildDir: String, bundleHash: String, prompt: Bool = true) throws -> Decision {
        let situation = try context()
        if store.isAllowed(canvasId: canvasId, bundleHash: bundleHash) { return .allowed }
        if denied.remove(bundleHash) != nil { return .denied }
        if pending[bundleHash] != nil || inFlight[bundleHash] != nil { return .pending }
        // A remount after a crash never asks: it needs a recorded decision for this exact bundle.
        guard prompt else { return .pending }
        guard let prompter else { throw CanvasControlError(code: "adapter_consent_required", message: "Running project code needs the user's confirmation and this build of Flight Deck cannot ask.") }
        let ticket = Pending(generation: generation, context: situation, bundleHash: bundleHash)
        pending[bundleHash] = ticket; inFlight[bundleHash] = ticket.generation
        let name = projectName()
        Task { [weak self, weak prompter] in
            let answer = await prompter?.confirm(project: name, buildDir: buildDir, bundleHash: bundleHash) ?? false
            self?.answered(answer, ticket)
        }
        let seconds = timeout
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            self?.expire(ticket)
        }
        return .pending
    }
    private func expire(_ ticket: Pending) {
        guard let current = pending[ticket.bundleHash], current.generation == ticket.generation else { return }
        pending[ticket.bundleHash]?.expired = true
    }
    private func answered(_ allow: Bool, _ ticket: Pending) {
        // Bookkeeping belongs to this prompt only: a newer prompt for the same hash keeps its own entries.
        if inFlight[ticket.bundleHash] == ticket.generation { inFlight[ticket.bundleHash] = nil }
        let live = pending[ticket.bundleHash]
        if live?.generation == ticket.generation { pending[ticket.bundleHash] = nil }
        // A late answer, for another state of the world, records nothing and starts nothing.
        guard let live, live.generation == ticket.generation, live.generation == generation, !live.expired, live.context == ticket.context, (try? context()) == ticket.context else { discarded += 1; return }
        if allow {
            do { try store.allow(canvasId: canvasId, bundleHash: ticket.bundleHash); recorded += 1 } catch { discarded += 1 }
        } else { denied.insert(ticket.bundleHash) }
    }
    /// Disposal, switching away or runtime stop: open prompts stay open but whatever they answer is discarded.
    func cancelAll() { generation += 1; pending.removeAll(); denied.removeAll() }
}
