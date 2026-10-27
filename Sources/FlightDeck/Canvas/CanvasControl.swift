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
    private var stores: [String: CanvasStorage] = [:]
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
        if !value { for coordinator in coordinators.values { coordinator.disable() } }
        if value != lastEnablement { lastEnablement = value; onEnablementChanged?(value) }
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
        let store = try CanvasStorage(root: root.appendingPathComponent(registration.canvasId), authority: authority, canRead: { true }, canWrite: enabled)
        stores[registration.canvasId] = store; return store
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
            if let factory = self.runtimeFactory { return try factory(binding, storage, validate, replaying, lost) }
            return try CanvasWebView(binding: binding, storage: storage, resources: resources, validate: validate, canMutate: { [weak owner] in owner?.state == .ready }, replaying: replaying, processLoss: lost)
        }
        coordinators[registration.canvasId] = coordinator; return coordinator
    }
    private func metadata(_ r: Registration, coordinator: CanvasEngineCoordinator?) -> CanvasJSON {
        .object([("canvasId", .string(r.canvasId)), ("documentId", .string(r.documentId)), ("sessionId", .string(r.sessionId.uuidString)), ("projectId", .string(r.projectId.uuidString)), ("state", .string(enabled() ? (coordinator?.state.rawValue ?? "stopped") : "disabled")), ("engine", coordinator?.runtime?.information.flatMap { try? CanvasJSON.parse(Data($0.utf8)) } ?? .null), ("failure", coordinator?.failure.map(CanvasJSON.string) ?? .null)])
    }
}
