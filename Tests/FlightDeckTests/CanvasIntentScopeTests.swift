import XCTest
@testable import FlightDeck

@MainActor
final class CanvasIntentScopeTests: XCTestCase {
    private final class Scope {
        let projectA = UUID(), projectB = UUID(), session = UUID(), conversation = UUID()
        let endpoint = "uds:/fake-same-claude-endpoint"
        var project: UUID
        init() { project = projectA }
    }
    private final class SuspendedClaudeDestination: CanvasDeliveryChannel {
        let scope: Scope
        var waiting: CheckedContinuation<Void, Never>?
        var lookedUp = false
        var handoffs = 0
        init(_ scope: Scope) { self.scope = scope }
        var generation: String {
            CanvasJSON.array([.string(scope.project.uuidString), .string("claude"), .string("account"), .string(scope.conversation.uuidString), .string(scope.endpoint)]).hash
        }
        func destination(sessionId: String) async -> CanvasDeliveryDestination {
            if !lookedUp { lookedUp = true; await withCheckedContinuation { waiting = $0 } }
            return .init(generation: generation, availability: .ready)
        }
        func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome {
            handoffs += 1; return .accepted
        }
        func waitForLookup() async throws {
            for _ in 0..<1000 { if waiting != nil { return }; try await Task.sleep(nanoseconds: 1_000_000) }
            throw CanvasStorageError.invalid("destination lookup did not suspend")
        }
        func resume() { waiting?.resume(); waiting = nil }
    }
    private func append(_ grant: CanvasDeliveryGrant, binding: CanvasStorageAuthority) throws -> CanvasAppendRequest {
        let descriptor = try CanvasJSON.parse(JSONEncoder().encode(grant.descriptor))
        let command = CanvasJSON.object([("descriptor", descriptor)])
        let event = CanvasJSON.object([("schemaVersion",.number(1)),("canvasId",.string(binding.canvasId)),("documentId",.string(binding.documentId)),("sessionId",.string(binding.sessionId)),("eventId",.string(grant.descriptor.messageId)),("actorId",.string("canvas-user")),("scopeId",.string("root")),("branchId",.string("main")),("baseRevision",.string("r1")),("revision",.string("r1")),("transactionId",.string(grant.descriptor.messageId)),("kind",.string("feedback.sent")),("payload",descriptor)])
        return try CanvasAppendRequest(data: CanvasJSON.object([("canvasId",.string(binding.canvasId)),("lease",try CanvasJSON.parse(JSONEncoder().encode(binding.lease))),("requestId",.string(grant.descriptor.messageId)),("command",command),("requestHash",.string(command.hash)),("expectedSeq",.number(0)),("events",.array([.object([("body",event)])])),("snapshot",.null),("blobRefs",.array([])),("deliveries",.array([descriptor])),("deliveryIntents",.array([.string(grant.intent)]))]).data)
    }
    private func exercise(moveDuringLookup: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-i1-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = Scope(), channel = SuspendedClaudeDestination(scope)
        let registration = CanvasControl.Registration(canvasId: UUID().uuidString.lowercased(), documentId: UUID().uuidString, sessionId: scope.session, projectId: scope.projectA)
        let binding = CanvasStorageAuthority(canvasId: registration.canvasId, documentId: registration.documentId, sessionId: scope.session.uuidString, lease: .init(instanceId: "engine", generation: "1"))
        let storage = try CanvasStorage(root: root.appendingPathComponent("journal"), authority: binding, canRead: { true }, canWrite: { true })
        let delivery = CanvasDelivery(channel: channel, enabled: { true }), authority = delivery.authority
        storage.validateDeliveryIntent = { authority.validate($0, token: $1, binding: $2) }
        let control = CanvasControl(root: root, resources: root, enabled: { true }, ownerProject: { id in id == scope.session ? scope.project : nil })
        let hash = try storage.putBlob(Data("{\"comment\":\"project-A context\"}".utf8), binding: binding)
        let descriptor = CanvasDeliveryDescriptor(messageId: "scope-action", destinationSessionId: binding.sessionId, action: "send-comments", contextHash: hash)
        let handler = control.deliveryIntentHandler(registration: registration, binding: binding, storage: storage, delivery: delivery)
        let pending = Task { try await handler(descriptor) }
        defer { channel.resume() }
        try await channel.waitForLookup()
        let conversation = scope.conversation, endpoint = scope.endpoint
        if moveDuringLookup { scope.project = scope.projectB }
        channel.resume()
        var grant: CanvasDeliveryGrant?
        do { grant = try await pending.value }
        catch CanvasStorageError.authority { if !moveDuringLookup { XCTFail("stable origin refused") } }
        XCTAssertEqual(scope.conversation, conversation); XCTAssertEqual(scope.endpoint, endpoint)
        if moveDuringLookup {
            XCTAssertNil(grant, "old canvas exposed a usable grant after its tab moved A to B")
            var refused = descriptor; refused.destinationGeneration = channel.generation
            let attempt = grant ?? CanvasDeliveryGrant(descriptor: refused, intent: "no-grant")
            XCTAssertThrowsError(try storage.append(append(attempt, binding: binding), binding: binding), "moved origin accepted an outbox row")
            await delivery.drain(storage: storage, binding: binding)
            XCTAssertEqual(try storage.load(canvasId: binding.canvasId).lastSeq, 0)
            XCTAssertTrue(try storage.pendingDeliveries(binding: binding).isEmpty)
            XCTAssertEqual(channel.handoffs, 0, "project-A context handed off after move to B")
        } else {
            let grant = try XCTUnwrap(grant)
            XCTAssertFalse(try storage.append(append(grant, binding: binding), binding: binding).duplicate)
            await delivery.drain(storage: storage, binding: binding)
            XCTAssertEqual(channel.handoffs, 1)
        }
    }
    func testMoveDuringClaudeLookupRejectsGrantOutboxAndHandoffForOriginalCanvas() async throws { try await exercise(moveDuringLookup: true) }
    func testUnchangedOriginStillAuthorizesAfterSuspendedClaudeLookup() async throws { try await exercise(moveDuringLookup: false) }
}
