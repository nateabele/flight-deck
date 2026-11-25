import Foundation
import FleetKit

// Native authority is independent of skill delivery and any cached agent instructions.
enum CanvasPreferences {
    static let enabledKey = "FlightDeckCanvasEnabled"
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: enabledKey) }
}

@MainActor final class CanvasControl {
    struct Registration: Codable {
        let canvasId: String
        let documentId: String
        /// The identity the canvas's storage and engine are bound to: the originating tab, or, for an intake's canvas, the intake.
        let sessionId: UUID
        let projectId: UUID
        /// Absent on every canvas made before comps: a tab's canvas. Present for a canvas an intake owns.
        var owner: Owner? = nil
    }
    /// `{kind:"intake", intakeId, visualId, projectId}`. The canvas outlives any tab: closing one deletes nothing.
    struct Owner: Codable, Equatable {
        let kind: String
        let intakeId: UUID
        let visualId: String
        let projectId: UUID
    }
    /// Who is asking. A socket caller is verified by the control socket; `.app` is the app itself (a view or the provider
    /// host in this process), which holds no token because it never crosses the socket.
    enum Authority { case socket(ControlCaller, ControlScopeLevel), app }
    private let root: URL
    private let resources: URL
    private let enabled: () -> Bool
    private var lastEnablement: Bool
    var onEnablementChanged: ((Bool) -> Void)?
    var skillDeliveryStatus: (() -> String)?
    private let ownerProject: (UUID) -> UUID?
    private var registrations: [Registration]?
    private var coordinators: [String: CanvasEngineCoordinator] = [:]
    private var deliveries: [String: CanvasDelivery] = [:]
    var deliveryChannel: CanvasDeliveryChannel?
    private var deliveryTimer: Task<Void, Never>?
    private var deliveryDelay: Double = 5
    /// First poll interval in seconds; tests shorten it. Each idle pass doubles it, up to 60 s.
    var deliveryBaseDelay: Double = 5
    var isDeliveryPollingArmed: Bool { deliveryTimer != nil }
    private(set) var deliveryPollingStarts = 0
    private var stores: [String: CanvasStorage] = [:]
    /// Project ID to its folder, provided by the app. Without it, canvases have no project access.
    var projectRoot: ((UUID) -> URL?)?
    /// An intake's project, or nil for an intake that does not exist. Without it no intake can own a canvas.
    var intakeProject: ((UUID) -> UUID?)?
    /// Where an intake canvas's comments go. Planning v2 installs both; until then `threads_unavailable`.
    var intakeInbox: IntakeThreadInbox?
    var intakeThread: ((UUID, String) -> String?)?
    /// Draws exported pages to PNGs. Tests inject a double; production is `CanvasSnapshotter`.
    var snapshotRenderer: CanvasSnapshotRendering?
    /// Asks the user before project code runs. Production shows a native alert; tests inject a double. Without one,
    /// the isolated adapter refuses with `adapter_consent_required`.
    var adapterPrompter: CanvasAdapterPrompting?
    var runtimeFactory: ((CanvasStorageAuthority, CanvasStorage, @escaping () throws -> Void, @escaping () throws -> Void, @escaping () -> Void) throws -> CanvasEngineRuntime)?
    init(root: URL, resources: URL, enabled: @escaping () -> Bool, ownerProject: @escaping (UUID) -> UUID?) {
        self.lastEnablement = enabled()
        self.root = root; self.resources = resources; self.enabled = enabled; self.ownerProject = ownerProject
    }
    var setPreference: ((Bool) -> Void)?
    var isEnabled: Bool { enabled() }
    func setEnabled(_ value: Bool) { setPreference?(value); refreshEnablement() }
    func refreshEnablement() {
        let value = enabled()
        if !value { for delivery in deliveries.values { delivery.authority.revoke() }; for coordinator in coordinators.values { coordinator.disable() } }
        if value != lastEnablement { lastEnablement = value; onEnablementChanged?(value) }
        if value { startDeliveryTimer() }
    }
    func request(_ request: WireCanvasRequest, caller: ControlCaller, scope: ControlScopeLevel) async throws -> String {
        try await perform(request, authority: .socket(caller, scope))
    }
    /// The same operations for a caller inside the app, with no token: the attachment view and the provider host.
    func appRequest(_ request: WireCanvasRequest) async throws -> String { try await perform(request, authority: .app) }
    private func perform(_ request: WireCanvasRequest, authority: Authority) async throws -> String {
        var scope = ControlScopeLevel.full, caller = ControlCaller.human
        if case .socket(let who, let level) = authority {
            guard who != .invalid else { throw CanvasControlError(code: "out_of_scope", message: "Invalid local-control caller.") }
            caller = who; scope = level
        }
        try CanvasCommands.validate(request)
        if case .socket = authority, !ControlScope.permits(.canvas(request), level: scope, caller: caller) { throw CanvasControlError(code: "out_of_scope", message: "Canvas operation exceeds local-control scope.") }
        // Reading and exporting work with Canvas off: they never start an engine. Everything else needs it on.
        if !["read", "export", "status"].contains(request.operation) && !enabled() { refreshEnablement(); throw CanvasControlError(code: "canvas_disabled", message: "Enable Canvas in Settings → Devices.") }
        try loadRegistrations()
        if request.operation == "create", request.intake != nil { return try await createIntakeCanvas(request, authority: authority) }
        if request.operation == "create" {
            let session: UUID
            switch authority {
            case .app:
                guard let id = request.session else { throw CanvasControlError(code: "session_required", message: "canvas create needs a session.") }; session = id
            case .socket:
                switch caller {
                case .session(let id):
                    guard request.session == nil || request.session == id else { throw CanvasStorageError.authority }; session = id
                case .human:
                    guard let id = request.session else { throw CanvasControlError(code: "session_required", message: "canvas create requires --session outside a tab.") }; session = id
                case .invalid: throw CanvasStorageError.authority
                case .intakeRunner: throw CanvasControlError(code: "out_of_scope", message: "An intake runner makes canvases with --intake.")
                }
            }
            guard let project = ownerProject(session) else { throw CanvasControlError(code: "unknown_session", message: "Canvas requires an existing originating tab.") }
            let registration = Registration(canvasId: UUID().uuidString.lowercased(), documentId: UUID().uuidString.lowercased(), sessionId: session, projectId: project)
            var next = registrations!; next.append(registration)
            try save(next); registrations = next
            let coordinator = try coordinator(for: registration); coordinator.start()
            return metadata(registration, coordinator: coordinator).json
        }
        guard let id = request.canvasId, let registration = registrations!.first(where: { canvasExact($0.canvasId, id) }) else { throw CanvasControlError(code: "unknown_canvas", message: "No registered canvas has that ID.") }
        // Ownership applies to reads too: scope policy cannot know a canvas's owner.
        try authorize(registration, authority: authority)
        if request.operation == "export-checkpoint" { return try await exportCheckpoint(registration, request) }
        if request.operation == "snapshot" { return try await snapshot(registration, request) }
        if request.operation == "read" { return try readPage(registration, request) }
        if request.operation == "export" {
            let store = try storage(for: registration)
            if let out = request.out { return try await exportArchive(store, registration, out) }
            // The inline form is one transport line. An archive that cannot fit is never built: it is refused with the way out.
            guard try store.archiveEstimate(canvasId: id) <= Self.inlineArchiveLimit else {
                throw CanvasControlError(code: "export_too_large", message: "This canvas's archive is too large to return in one reply (the control transport carries 4 MiB per message). Run `flightdeck canvas export \(id) --out DIR` to write it to a folder.")
            }
            return String(decoding: try store.export(canvasId: id), as: UTF8.self)
        }
        if request.operation == "status" { return metadata(registration, coordinator: coordinators[id]).json }
        let coordinator = try coordinator(for: registration)
        if request.operation == "open" { coordinator.open(); return metadata(registration, coordinator: coordinator).json }
        guard let json = request.json else { throw CanvasControlError(code: "canvas_request", message: "apply requires a complete semantic JSON command.") }
        if request.operation == "stream" { return try await coordinator.stream(json) }
        return try await coordinator.apply(json)
    }
    /// An inline archive must fit well inside the 4 MiB transport line even after JSON string escaping; larger ones go through `--out`.
    static let inlineArchiveLimit = 2 * 1024 * 1024
    /// One `read` page: at most this many bytes of event bodies (an escaped frame stays under the transport cap), and no single event larger than `readEventLimit`.
    static let readPageBytes = 1_500_000, readEventLimit = 3 * 1024 * 1024
    /// The most one `read` reply may weigh as the transport frame it travels in. Mutable only so a test can make the trimming observable.
    static var readWireLimit = TimelineLimits.maximumMessageSize - 4096
    private func readPage(_ registration: Registration, _ request: WireCanvasRequest) throws -> String {
        let id = registration.canvasId, store = try storage(for: registration)
        let after = Int64(request.after ?? 0), limit = request.limit ?? CanvasStorage.recoveryPageEvents
        let header = try store.load(canvasId: id, fullReplay: true, header: true)
        var events = try store.events(canvasId: id, after: after, limit: limit, maxBytes: Self.readPageBytes)
        func tooLarge(_ event: CanvasStoredEvent) -> CanvasControlError {
            CanvasControlError(code: "read_event_too_large", message: "Event \(event.seq) is \(event.body.count) bytes, more than one reply carries. Run `flightdeck canvas export \(id) --out DIR` to read it from the archive.")
        }
        if let big = events.first(where: { $0.body.count > Self.readEventLimit }) { throw tooLarge(big) }
        // The reply is JSON that the transport encodes again as one String, so quotes and backslashes escape twice. Bound the frame as it will
        // be sent, and trim the page until it fits; one event that cannot fit alone is refused with the way out.
        while true {
            let recovery = try CanvasJSON.parse(CanvasRecoveryBundle(lastSeq: header.lastSeq, snapshot: nil, events: events).wireData())
            let next: CanvasJSON = events.last.map { $0.seq < header.lastSeq ? .number(Double($0.seq)) : .null } ?? .null
            let reply = CanvasJSON.object([("registration", metadata(registration, coordinator: coordinators[id])), ("recovery", recovery),
                                           ("page", .object([("after", .number(Double(after))), ("limit", .number(Double(limit))), ("returned", .number(Double(events.count))), ("nextAfter", next)]))]).json
            if Self.wireSize(of: reply) <= Self.readWireLimit { return reply }
            // Metadata is bounded on its own (`metadata`), so an empty page that still does not fit is not expected; if it ever happens it is refused small.
            switch events.count {
            case 0: throw CanvasControlError(code: "read_too_large", message: "The canvas's registration alone is more than one reply carries. Run `flightdeck canvas export \(id) --out DIR` to read the journal from the archive.")
            case 1: throw tooLarge(events[0])
            default: events = Array(events.prefix(events.count / 2))
            }
        }
    }
    /// The bytes a canvas reply occupies on the control transport: the `canvas` frame that carries it as a String, escaped, plus its line end.
    static func wireSize(of json: String) -> Int {
        ((try? JSONEncoder().encode(ServerFrame.canvas(cid: Int.max, json: json)).count) ?? Int.max) + 1
    }
    /// The archive of one canvas written into a folder the caller named. Serialization and blob reads run off the main actor.
    private func exportArchive(_ store: CanvasStorage, _ registration: Registration, _ out: String) async throws -> String {
        let canvasId = registration.canvasId
        return try await Task.detached(priority: .utility) { try CanvasArchiveWriter.write(store: store, canvasId: canvasId, out: out).json }.value
    }
    /// An intake's canvas accepts that intake's runner and the app, whatever the scope level, and refuses every other caller:
    /// a tab's token, another intake's runner, a bare shell. A tab's canvas keeps its old rule and refuses runners.
    private func authorize(_ registration: Registration, authority: Authority) throws {
        if let owner = registration.owner {
            if case .app = authority { return }
            if case .socket(.intakeRunner(let intake), _) = authority, intake == owner.intakeId { return }
            throw CanvasControlError(code: "out_of_scope", message: "This canvas belongs to an intake; only that intake's runner can use it.")
        }
        guard case .socket(let caller, let scope) = authority else { return }
        if case .intakeRunner = caller { throw CanvasControlError(code: "out_of_scope", message: "Canvas belongs to a tab.") }
        if case .session(let session) = caller, scope != .full, session != registration.sessionId { throw CanvasControlError(code: "out_of_scope", message: "Canvas belongs to another tab.") }
    }
    /// The project a canvas's origin lives in now: its tab's, or its intake's. Nil when the origin is gone.
    private func originProject(_ registration: Registration) -> UUID? {
        if let owner = registration.owner { return intakeProject?(owner.intakeId) }
        return ownerProject(registration.sessionId)
    }
    /// One canvas per (intake, visual): a repeat returns it, also after a restart. Closing a tab never touches it.
    private func createIntakeCanvas(_ request: WireCanvasRequest, authority: Authority) async throws -> String {
        guard let intake = request.intake, let visual = request.visual else { throw CanvasStorageError.invalid("create fields") }
        switch authority {
        case .app: break
        case .socket(let caller, _):
            guard case .intakeRunner(let id) = caller, id == intake else { throw CanvasControlError(code: "out_of_scope", message: "Only that intake's runner can make its canvases.") }
        }
        guard let project = intakeProject?(intake) else { throw CanvasControlError(code: "out_of_scope", message: "No such intake for this caller.") }
        let registration: Registration
        if let existing = registrations!.first(where: { $0.owner?.intakeId == intake && $0.owner?.visualId == visual }) { registration = existing }
        else {
            registration = Registration(canvasId: UUID().uuidString.lowercased(), documentId: UUID().uuidString.lowercased(), sessionId: intake, projectId: project,
                owner: Owner(kind: "intake", intakeId: intake, visualId: visual, projectId: project))
            var next = registrations!; next.append(registration)
            try save(next); registrations = next
        }
        let coordinator = try coordinator(for: registration); coordinator.start()
        return metadata(registration, coordinator: coordinator).json
    }
    // Both write only into a folder the caller named, and only after TypeScript produced the plan from the retained checkpoint.
    private func exportPlan(_ registration: Registration, checkpointId: String, player: Bool = false) async throws -> CanvasCheckpointExportPlan {
        let coordinator = try coordinator(for: registration)
        let query = CanvasJSON.object([("kind", .string("checkpoint.export")), ("checkpointId", .string(checkpointId))] + (player ? [("player", .bool(true))] : [])).json
        return try CanvasCheckpointExportPlan(reply: try await coordinator.apply(query), canvas: registration.canvasId, document: registration.documentId, player: player)
    }
    private func exportCheckpoint(_ registration: Registration, _ request: WireCanvasRequest) async throws -> String {
        let plan = try await exportPlan(registration, checkpointId: request.checkpointId!, player: request.player == true)
        let store = try storage(for: registration)
        let files = try CanvasExportWriter.write(plan, to: request.out!) { try store.getBlob($0, canvasId: registration.canvasId) }
        return CanvasJSON.object([("entry", .string(plan.entry)), ("files", .array(files.map(CanvasJSON.string))), ("checkpointId", .string(plan.checkpointId)), ("treeHash", .string(plan.treeHash))]).json
    }
    /// The export folder of one checkpoint, reused by snapshots and the attachment view. Exports are immutable, so a folder the completion
    /// record vouches for (this canvas, its registered document, the checkpoint, every byte) is used as it is and the engine is not asked: an
    /// older checkpoint may be one this build can no longer draw. A folder that is there and does NOT verify is refused, never rewritten or served.
    func exportFolder(canvasId: String, checkpointId: String) async throws -> URL {
        try loadRegistrations()
        guard let registration = registrations?.first(where: { canvasExact($0.canvasId, canvasId) }) else { throw CanvasControlError(code: "unknown_canvas", message: "No registered canvas has that ID.") }
        let cache = CanvasExportCache(root: root.appendingPathComponent("exports", isDirectory: true))
        let folder = cache.folder(canvasId: canvasId, checkpointId: checkpointId), fm = FileManager.default
        if fm.fileExists(atPath: folder.path) {
            // A cache is no older than the checkpoint it came from, but a build before history captures became internal (Ruling 2) could have cached one. The engine decides what
            // a user checkpoint is, so it is asked first, through the same coordinator (lease, readiness) an uncached export uses; nothing is served on a hit that a miss would refuse.
            try await requireUserCheckpoint(registration, checkpointId)
            guard cache.verified(folder, canvasId: canvasId, documentId: registration.documentId, checkpointId: checkpointId) != nil else {
                throw CanvasControlError(code: "export_cache_invalid", message: "The saved export of this checkpoint does not match its completion record. It was not used and not replaced; remove \(folder.path) to make it again.")
            }
            return folder
        }
        let plan = try await exportPlan(registration, checkpointId: checkpointId)
        let store = try storage(for: registration)
        do {
            try CanvasExportWriter.write(plan, to: folder.path) { try store.getBlob($0, canvasId: canvasId) }
            try cache.seal(plan, in: folder, canvasId: canvasId, documentId: registration.documentId)
        } catch { try? fm.removeItem(at: folder); throw error }
        return folder
    }
    /// `checkpoint.list` names exactly the checkpoints a user made; a history capture (rollback bookkeeping) is in the engine's index but never listed, so an ID that is
    /// not listed is refused as `checkpoint_internal`, the same code the engine gives an uncached request for it.
    private func requireUserCheckpoint(_ registration: Registration, _ checkpointId: String) async throws {
        let coordinator = try coordinator(for: registration)
        let list = try CanvasJSON.parse(Data(try await coordinator.apply(#"{"kind":"checkpoint.list"}"#).utf8))
        guard list["checkpoints"]?.list?.contains(where: { $0["id"]?.text == checkpointId }) == true else {
            throw CanvasControlError(code: "checkpoint_internal", message: "history captures are internal rollback bookkeeping; name a checkpoint you created")
        }
    }
    private func snapshot(_ registration: Registration, _ request: WireCanvasRequest) async throws -> String {
        let folder = try await exportFolder(canvasId: registration.canvasId, checkpointId: request.checkpointId!)
        let renderer = snapshotRenderer ?? CanvasSnapshotter()
        let results = try await renderer.render(folder: folder, screens: request.screens ?? [], viewports: request.viewports ?? [], to: try CanvasConfinedFolder.destination(request.out!))
        let manifest = try CanvasExportManifest.read(folder)
        return CanvasJSON.object([("files", .array(results.map { .string($0.file) })), ("checkpointId", .string(request.checkpointId!)), ("treeHash", .string(manifest.hashes.treeHash)),
            ("captures", .array(results.map { .object([("screen", .string($0.screen)), ("viewport", .string($0.viewport)), ("file", .string($0.file)), ("pixelWidth", .number(Double($0.pixelWidth))), ("pixelHeight", .number(Double($0.pixelHeight))), ("samples", .number(Double($0.samples))), ("layout", .string($0.layout))]) }))]).json
    }
    private func loadRegistrations() throws {
        if registrations != nil { return }
        let file = root.appendingPathComponent("canvases.json")
        guard FileManager.default.fileExists(atPath: file.path) else { registrations = []; return }
        guard !(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink ?? false) else { throw CanvasStorageError.authority }
        let records = try JSONDecoder().decode([Registration].self, from: Data(contentsOf: file))
        guard records.allSatisfy({ UUID(uuidString: $0.canvasId)?.uuidString.lowercased() == $0.canvasId && UUID(uuidString: $0.documentId) != nil }), Set(records.map(\.canvasId)).count == records.count else { throw CanvasStorageError.invalid("Canvas registrations") }
        registrations = records
    }
    // No data-protection class on the registry: on macOS 26 `completeFileProtectionUnlessOpen` writes without error and then refuses every read (EPERM),
    // which lost every registered canvas on the next launch. The folder is 0700 and the file 0600.
    private func save(_ records: [Registration]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: root.appendingPathComponent("canvases.json"), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent("canvases.json").path)
    }
    private func storage(for registration: Registration) throws -> CanvasStorage {
        if let store = stores[registration.canvasId] { return store }
        let authority = CanvasStorageAuthority(canvasId: registration.canvasId, documentId: registration.documentId, sessionId: registration.sessionId.uuidString, lease: .init(instanceId: "stopped", generation: UUID().uuidString))
        let delivery = deliveryChannel.map { CanvasDelivery(channel: $0, enabled: enabled) }
        let store = try CanvasStorage(root: root.appendingPathComponent(registration.canvasId), authority: authority, canRead: { true }, canWrite: enabled,
                                      sealer: CanvasSnapshotSealer(keyURL: root.appendingPathComponent(".snapshot-seal-key")))
        if let delivery {
            if let owner = registration.owner {
                delivery.intake = CanvasIntakeBinding(intakeId: owner.intakeId, visualId: owner.visualId,
                    inbox: { [weak self] in self?.intakeInbox }, thread: { [weak self] in self?.intakeThread?(owner.intakeId, owner.visualId) })
            }
            store.validateDeliveryIntent = { [weak delivery] descriptor, token, binding in
                delivery?.authority.validate(descriptor, token: token, binding: binding) ?? false
            }
            deliveries[registration.canvasId] = delivery
        }
        stores[registration.canvasId] = store
        startDeliveryTimer()
        return store
    }
    private func coordinator(for registration: Registration) throws -> CanvasEngineCoordinator {
        if let coordinator = coordinators[registration.canvasId] { return coordinator }
        let storage = try storage(for: registration)
        let resources = self.resources
        let coordinator = CanvasEngineCoordinator(storage: storage, enabled: enabled) { [weak self] lease in
            guard let self, let owner = self.coordinators[registration.canvasId] else { throw CanvasStorageError.authority }
            let binding = CanvasStorageAuthority(canvasId: registration.canvasId, documentId: registration.documentId, sessionId: registration.sessionId.uuidString, lease: lease)
            let validate = { [weak owner] in guard let owner else { throw CanvasStorageError.authority }; try owner.check(lease) }
            let replaying = { [weak owner] in
                guard let owner else { throw CanvasStorageError.authority }; try owner.check(lease)
                if owner.state == .loading { try owner.replaying(lease) }
            }
            let lost: () -> Void = { [weak owner] in owner?.processLost(lease) }
            let runtime: CanvasEngineRuntime
            if let factory = self.runtimeFactory { runtime = try factory(binding, storage, validate, replaying, lost) }
            else {
                let view = try CanvasWebView(binding: binding, storage: storage, resources: resources, validate: validate, canMutate: { [weak owner] in owner?.state == .ready }, replaying: replaying, processLoss: lost)
                view.bridge.projectAccess = self.projectAccess(registration: registration)
                // The isolated project adapter: a separate web view, mounted only when the shell asks for a named
                // build folder of THIS canvas's project. It stops with this runtime.
                let consent = CanvasAdapterConsentGate(canvasId: registration.canvasId, store: CanvasAdapterConsentFile(root: self.root), prompter: self.adapterPrompter,
                    projectName: { [weak self] in self?.projectRoot?(registration.projectId)?.lastPathComponent ?? "this project" },
                    context: { [weak self] in
                        // Valid only while Canvas is on, this engine lease is current and the tab still lives in the project.
                        try validate()
                        guard let self, self.originProject(registration) == registration.projectId else { throw CanvasControlError(code: "project_foreign", message: "The originating tab or intake no longer belongs to this canvas's project.") }
                        return "\(registration.canvasId)|\(registration.projectId)|\(registration.sessionId)|\(lease.generation)"
                    })
                let adapters = CanvasProjectAdapterHost(makeAccess: { [weak self] dir in self?.projectAccess(registration: registration, prefix: dir, limits: .adapter) }, validate: validate, consent: consent)
                adapters.onViewChanged = { [weak view] adapter in view?.attachAdapter(adapter) }
                view.bridge.adapterHost = adapters; view.onStop = { [weak adapters] in adapters?.dispose() }
                if let delivery = self.deliveries[registration.canvasId] {
                    view.bridge.deliveryIntent = self.deliveryIntentHandler(registration: registration, binding: binding, storage: storage, delivery: delivery)
                    view.bridge.didAppend = { [weak self] request in
                        delivery.authority.consume(request.deliveryIntents)
                        Task { await delivery.drain(storage: storage, binding: binding) }
                        self?.startDeliveryTimer()
                    }
                }
                runtime = view
            }
            // A new lease is the only point where queued rows become drainable, so a
            // cached store or a timer stopped during a lease-less read rearms here.
            if let delivery = self.deliveries[registration.canvasId] {
                Task { await delivery.drain(storage: storage, binding: binding) }
                self.startDeliveryTimer()
            }
            return runtime
        }
        coordinators[registration.canvasId] = coordinator; return coordinator
    }
    /// Read-only project access bound to this canvas's originating tab and project. Each call
    /// re-checks enablement and that the tab still lives in the project it registered with.
    func projectAccess(canvasId: String) -> CanvasProjectAccess? {
        try? loadRegistrations()
        guard let registration = registrations?.first(where: { canvasExact($0.canvasId, canvasId) }) else { return nil }
        return projectAccess(registration: registration)
    }
    private func projectAccess(registration: Registration, prefix: String = "", limits: CanvasProjectAccess.Limits = .init()) -> CanvasProjectAccess? {
        guard let provider = projectRoot else { return nil }
        return CanvasProjectAccess(root: { provider(registration.projectId) }, limits: limits, prefix: prefix, authorize: { [weak self] in
            guard let self, self.enabled() else { throw CanvasControlError(code: "canvas_disabled", message: "Enable Canvas in Settings → Devices.") }
            guard self.originProject(registration) == registration.projectId else {
                throw CanvasControlError(code: "project_foreign", message: "The originating tab no longer belongs to this canvas's project.")
            }
        })
    }
    func coordinator(forTesting canvasId: String) -> CanvasEngineCoordinator? { coordinators[canvasId] }
    func delivery(forTesting canvasId: String) -> CanvasDelivery? { deliveries[canvasId] }
    // Shared by the real bridge and fake-channel tests of native scope across awaits.
    func deliveryIntentHandler(registration: Registration, binding: CanvasStorageAuthority, storage: CanvasStorage, delivery: CanvasDelivery) -> (CanvasDeliveryDescriptor) async throws -> CanvasDeliveryGrant {
        return { [weak self] descriptor in
            // A closed origin may retain a local failed/inbox row. A moved live
            // tab cannot authorize delivery into a different project's context.
            @MainActor func originStillOwns() -> Bool {
                guard let self else { return false }
                let current = self.originProject(registration)
                return current == nil || current == registration.projectId
            }
            guard originStillOwns() else { throw CanvasStorageError.authority }
            let grant = try await delivery.intent(descriptor, binding: binding, storage: storage)
            // Destination lookup suspends; the tab can move projects meanwhile. Check
            // again and withdraw the unused grant so it can never back an outbox row.
            guard originStillOwns() else {
                delivery.authority.consume([grant.intent])
                throw CanvasStorageError.authority
            }
            return grant
        }
    }
    // Polls only while a leased canvas has queued rows. Each idle pass doubles the wait
    // (5 s up to 60 s). A canvas without a lease cannot drain, so it does not keep the
    // timer alive; acquiring a lease, a commit, or re-enabling Canvas rearms it.
    private func startDeliveryTimer() {
        deliveryDelay = deliveryBaseDelay
        guard deliveryTimer == nil else { return }
        deliveryPollingStarts += 1
        deliveryTimer = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.deliveryDelay else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self else { return }
                var queued = 0
                for (id, delivery) in self.deliveries {
                    guard let registration = self.registrations?.first(where: { $0.canvasId == id }), let storage = self.stores[id], let lease = self.coordinators[id]?.lease else { continue }
                    let binding = CanvasStorageAuthority(canvasId: id, documentId: registration.documentId, sessionId: registration.sessionId.uuidString, lease: lease)
                    if self.enabled() { await delivery.drain(storage: storage, binding: binding) }
                    queued += (try? storage.pendingDeliveries(binding: binding).count) ?? 0
                }
                if queued == 0 { self.deliveryTimer = nil; return }
                self.deliveryDelay = min(self.deliveryDelay * 2, max(60, self.deliveryBaseDelay))
            }
        }
    }
    /// What the engine reports about itself (a saved query reply) is carried only up to this size; a larger one is replaced by a marker, so metadata can never be what makes a reply too big for the transport.
    static let engineInformationLimit = 64 * 1024
    private func metadata(_ r: Registration, coordinator: CanvasEngineCoordinator?) -> CanvasJSON {
        var engine: CanvasJSON = .null
        if let information = coordinator?.runtime?.information {
            engine = information.utf8.count > Self.engineInformationLimit ? .object([("omitted", .string("too_large")), ("bytes", .number(Double(information.utf8.count)))]) : ((try? CanvasJSON.parse(Data(information.utf8))) ?? .null)
        }
        let owner: CanvasJSON = r.owner.map { .object([("kind", .string($0.kind)), ("intakeId", .string($0.intakeId.uuidString)), ("visualId", .string($0.visualId)), ("projectId", .string($0.projectId.uuidString))]) } ?? .null
        return .object([("owner", owner), ("canvasId", .string(r.canvasId)), ("documentId", .string(r.documentId)), ("sessionId", .string(r.sessionId.uuidString)), ("projectId", .string(r.projectId.uuidString)), ("state", .string(enabled() ? (coordinator?.state.rawValue ?? "stopped") : "disabled")), ("engine", engine), ("failure", coordinator?.failure.map(CanvasJSON.string) ?? .null)])
    }
}
