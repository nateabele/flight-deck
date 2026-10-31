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
        let sessionId: UUID
        let projectId: UUID
    }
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
        guard caller != .invalid else { throw CanvasControlError(code: "out_of_scope", message: "Invalid local-control caller.") }
        try CanvasCommands.validate(request)
        guard ControlScope.permits(.canvas(request), level: scope, caller: caller) else { throw CanvasControlError(code: "out_of_scope", message: "Canvas operation exceeds local-control scope.") }
        if !request.isReadOnly && !enabled() { refreshEnablement(); throw CanvasControlError(code: "canvas_disabled", message: "Enable Canvas in Settings → Devices.") }
        try loadRegistrations()
        if request.operation == "create" {
            let session: UUID
            switch caller {
            case .session(let id):
                guard request.session == nil || request.session == id else { throw CanvasStorageError.authority }; session = id
            case .human:
                guard let id = request.session else { throw CanvasControlError(code: "session_required", message: "canvas create requires --session outside a tab.") }; session = id
            case .invalid: throw CanvasStorageError.authority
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
        if case .session(let session) = caller, scope != .full, session != registration.sessionId { throw CanvasControlError(code: "out_of_scope", message: "Canvas belongs to another tab.") }
        if request.operation == "read" {
            let replay = try CanvasJSON.parse(storage(for: registration).load(canvasId: id, fullReplay: true).wireData())
            return CanvasJSON.object([("registration", metadata(registration, coordinator: coordinators[id])), ("recovery", replay)]).json
        }
        if request.operation == "export" { return String(decoding: try storage(for: registration).export(canvasId: id), as: UTF8.self) }
        if request.operation == "status" { return metadata(registration, coordinator: coordinators[id]).json }
        let coordinator = try coordinator(for: registration)
        if request.operation == "open" { coordinator.open(); return metadata(registration, coordinator: coordinator).json }
        guard let json = request.json else { throw CanvasControlError(code: "canvas_request", message: "apply requires a complete semantic JSON command.") }
        if request.operation == "stream" { return try await coordinator.stream(json) }
        return try await coordinator.apply(json)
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
    private func save(_ records: [Registration]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: root.appendingPathComponent("canvases.json"), options: [.atomic, .completeFileProtectionUnlessOpen])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent("canvases.json").path)
    }
    private func storage(for registration: Registration) throws -> CanvasStorage {
        if let store = stores[registration.canvasId] { return store }
        let authority = CanvasStorageAuthority(canvasId: registration.canvasId, documentId: registration.documentId, sessionId: registration.sessionId.uuidString, lease: .init(instanceId: "stopped", generation: UUID().uuidString))
        let delivery = deliveryChannel.map { CanvasDelivery(channel: $0, enabled: enabled) }
        let store = try CanvasStorage(root: root.appendingPathComponent(registration.canvasId), authority: authority, canRead: { true }, canWrite: enabled)
        if let delivery {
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
                        guard let self, self.ownerProject(registration.sessionId) == registration.projectId else { throw CanvasControlError(code: "project_foreign", message: "The originating tab no longer belongs to this canvas's project.") }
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
            guard self.ownerProject(registration.sessionId) == registration.projectId else {
                throw CanvasControlError(code: "project_foreign", message: "The originating tab no longer belongs to this canvas's project.")
            }
        })
    }
    func coordinator(forTesting canvasId: String) -> CanvasEngineCoordinator? { coordinators[canvasId] }
    // Shared by the real bridge and fake-channel tests of native scope across awaits.
    func deliveryIntentHandler(registration: Registration, binding: CanvasStorageAuthority, storage: CanvasStorage, delivery: CanvasDelivery) -> (CanvasDeliveryDescriptor) async throws -> CanvasDeliveryGrant {
        return { [weak self] descriptor in
            // A closed origin may retain a local failed/inbox row. A moved live
            // tab cannot authorize delivery into a different project's context.
            func originStillOwns() -> Bool {
                guard let self else { return false }
                let current = self.ownerProject(registration.sessionId)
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
    private func metadata(_ r: Registration, coordinator: CanvasEngineCoordinator?) -> CanvasJSON {
        .object([("canvasId", .string(r.canvasId)), ("documentId", .string(r.documentId)), ("sessionId", .string(r.sessionId.uuidString)), ("projectId", .string(r.projectId.uuidString)), ("state", .string(enabled() ? (coordinator?.state.rawValue ?? "stopped") : "disabled")), ("engine", coordinator?.runtime?.information.flatMap { try? CanvasJSON.parse(Data($0.utf8)) } ?? .null), ("failure", coordinator?.failure.map(CanvasJSON.string) ?? .null)])
    }
}
