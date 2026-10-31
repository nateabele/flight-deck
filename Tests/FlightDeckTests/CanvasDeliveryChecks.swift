import Foundation
#if canImport(FlightDeck)
@testable import FlightDeck
#endif

// Shared by XCTest and a Foundation-only standalone executable. No app, window,
// helper, account, socket or model is instantiated by these delivery scenarios.
@MainActor enum CanvasDeliveryChecks {
    struct Failure: Error { let message: String }
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws { if try !condition() { throw Failure(message: message) } }
    static func refuses(_ body: () throws -> Void) throws { do { try body() } catch { return }; throw Failure(message: "expected refusal") }
    final class Channel: CanvasDeliveryChannel {
        var generation = "conversation-one"
        var availability: CanvasDeliveryDestination.Availability = .ready
        var calls: [(CanvasDeliveryDescriptor, String, Data)] = []
        var outcome: CanvasDeliveryOutcome = .accepted
        var loseAck = false
        var beforeRPC: (() throws -> Void)?
        func destination(sessionId: String) async -> CanvasDeliveryDestination { .init(generation: generation, availability: availability) }
        func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome {
            try beforeRPC?(); calls.append((descriptor, receiverId, context)); if loseAck { throw Failure(message: "ack lost after handoff") }; return outcome
        }
    }
    @MainActor final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-delivery-" + UUID().uuidString)
        var enabled = true
        let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "engine", generation: "1"))
        let channel = Channel()
        var worker: CanvasDelivery!
        var storage: CanvasStorage!
        init() throws {
            worker = CanvasDelivery(channel: channel, enabled: { [weak self] in self?.enabled == true })
            storage = try open()
        }
        func open() throws -> CanvasStorage {
            let store = try CanvasStorage(root: root, authority: binding, canRead: { true }, canWrite: { [weak self] in self?.enabled == true })
            let authority = worker!.authority
            store.validateDeliveryIntent = { descriptor, token, binding in authority.validate(descriptor, token: token, binding: binding) }
            return store
        }
        func grant(_ id: String = "message", bytes: Data = Data("{\"frozen\":true}".utf8)) async throws -> CanvasDeliveryGrant {
            let hash = try storage.putBlob(bytes, binding: binding)
            return try await worker.intent(.init(messageId: id, destinationSessionId: "session", action: "send-comments", contextHash: hash), binding: binding, storage: storage)
        }
        func request(_ grant: CanvasDeliveryGrant, token: String? = nil, seq: Int64 = 0) throws -> CanvasAppendRequest {
            let command = CanvasJSON.object([("messageId", .string(grant.descriptor.messageId)), ("descriptor",try CanvasJSON.parse(JSONEncoder().encode(grant.descriptor)))])
            let event = CanvasJSON.object([("schemaVersion",.number(1)),("canvasId",.string("canvas")),("documentId",.string("document")),("sessionId",.string("session")),("eventId",.string(grant.descriptor.messageId)),("actorId",.string("user")),("scopeId",.string("root")),("branchId",.string("main")),("baseRevision",.string("r1")),("revision",.string("r1")),("transactionId",.string(grant.descriptor.messageId)),("kind",.string("feedback.sent")),("payload",.null)])
            return try CanvasAppendRequest(data: CanvasJSON.object([("canvasId",.string("canvas")),("lease",try CanvasJSON.parse(JSONEncoder().encode(binding.lease))),("requestId",.string(grant.descriptor.messageId)),("command",command),("requestHash",.string(command.hash)),("expectedSeq",.number(Double(seq))),("events",.array([.object([("body",event)])])),("snapshot",.null),("blobRefs",.array([])),("deliveries",.array([try CanvasJSON.parse(JSONEncoder().encode(grant.descriptor))])),("deliveryIntents",.array([.string(token ?? grant.intent)]))]).data)
        }
        func commit(_ grant: CanvasDeliveryGrant) throws {
            _ = try storage.append(request(grant), binding: binding); worker.authority.consume([grant.intent])
        }
        func drain() async { await worker.drain(storage: storage, binding: binding) }
        func status(_ id: String = "message") throws -> String { try storage.deliveryStatus(id, canvasId: binding.canvasId) }
        deinit { try? FileManager.default.removeItem(at: root) }
    }
    static func atomicCommitAndAttempt() async throws {
        let f = try Fixture(), grant = try await f.grant()
        f.storage.beforeCommit = { throw Failure(message: "disk full") }
        try refuses { try f.commit(grant) }; try require(try f.storage.load(canvasId: "canvas").lastSeq == 0, "published failed commit")
        await f.drain(); try require(f.channel.calls.isEmpty, "effect before commit")
        f.storage.beforeCommit = nil; try f.commit(grant)
        f.channel.beforeRPC = { try require(try f.status() == "attempting", "RPC before durable attempting") }
        await f.drain(); try require(try f.status() == "delivered", "channel acceptance missing")
        try require(try f.storage.load(canvasId: "canvas").lastSeq == 1, "receipt changed journal clock")
        try require(f.channel.calls.count == 1, "wrong send count")
    }
    static func nativeAuthority() async throws {
        let f = try Fixture(), grant = try await f.grant()
        try refuses { _ = try f.storage.append(f.request(grant, token: "producer-json-flag"), binding: f.binding) }
        var wrong = grant.descriptor; wrong.destinationGeneration = "other-conversation"
        let forged = CanvasDeliveryGrant(descriptor: wrong, intent: grant.intent)
        try refuses { _ = try f.storage.append(f.request(forged), binding: f.binding) }
        let other = CanvasStorageAuthority(canvasId: "other", documentId: "document", sessionId: "session", lease: f.binding.lease)
        try refuses { _ = try f.storage.append(f.request(grant), binding: other) }
        try require(try f.storage.load(canvasId: "canvas").lastSeq == 0, "unauthorized row committed")
    }
    static func expiredAndDuplicate() async throws {
        let f = try Fixture(), grant = try await f.grant(); let request = try f.request(grant)
        try f.commit(grant); f.worker.authority.now = { Date().addingTimeInterval(120) }
        let ack = try f.storage.append(request, binding: f.binding); try require(ack.duplicate && ack.firstSeq == 1, "dedup after consumed intent/stale seq")
        f.enabled = false; try refuses { _ = try f.storage.append(request, binding: f.binding) }; f.enabled = true
        f.storage.replaceLease(.init(instanceId: "replacement", generation: "2")); try refuses { _ = try f.storage.append(request, binding: f.binding) }
    }
    static func expiredUncommittedIntent() async throws {
        let f = try Fixture(), grant = try await f.grant()
        f.worker.authority.now = { Date().addingTimeInterval(120) }
        try refuses { _ = try f.storage.append(f.request(grant), binding: f.binding) }
        try require(try f.storage.load(canvasId: "canvas").lastSeq == 0, "expired intent committed")
    }
    static func repinnedDestination() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant); f.channel.generation = "replacement-conversation"
        await f.drain(); try require(f.channel.calls.isEmpty && (try f.status()) == "failed", "redirected queued feedback")
    }
    static func unavailableFallback() async throws {
        for availability in [CanvasDeliveryDestination.Availability.closed, .unsupported] {
            let f = try Fixture(); f.channel.availability = availability; let grant = try await f.grant(); try f.commit(grant)
            await f.drain(); try require(f.channel.calls.isEmpty && (try f.status()) == "failed", "unsupported fallback sent")
            try require(try CanvasJSON.parse(f.storage.export(canvasId: "canvas"))["outbox"]?.list?.count == 1, "lost inbox fallback")
        }
    }
    static func busyOfflineResume() async throws {
        for availability in [CanvasDeliveryDestination.Availability.busy, .offline] {
            let f = try Fixture(); f.channel.availability = availability; let grant = try await f.grant(); try f.commit(grant)
            await f.drain(); try require(f.channel.calls.isEmpty && (try f.status()) == "queued", "unavailable RPC attempted")
            f.channel.availability = .ready; await f.drain(); await f.drain(); try require(f.channel.calls.count == 1, "resume duplicated")
        }
    }
    static func lostAcknowledgment() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant); f.channel.loseAck = true
        await f.drain(); try require(try f.status() == "uncertain", "ack loss claimed failure/success")
        await f.drain(); f.storage = try f.open(); await f.drain(); try require(f.channel.calls.count == 1, "ack loss blind retry")
    }
    static func restartAfterAttempt() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant)
        try require(try f.storage.claimDelivery("message", binding: f.binding), "cannot claim")
        f.storage = try f.open(); try require(try f.status() == "uncertain", "restart lost attempt")
        await f.drain(); try require(f.channel.calls.isEmpty, "restart retried unknown handoff")
    }
    static func restartBeforeAttempt() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant)
        f.worker = CanvasDelivery(channel: f.channel, enabled: { f.enabled }); f.storage = try f.open()
        await f.drain(); await f.drain(); try require(f.channel.calls.count == 1, "authorized unattempted row not resumed once")
    }
    static func disablePolicy() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant)
        f.enabled = false; f.worker.authority.revoke(); await f.drain(); try require(f.channel.calls.isEmpty, "sent while disabled")
        f.enabled = true; await f.drain(); try require(f.channel.calls.count == 1, "explicit authorized queued row lost")
    }
    static func receiptAfterLeaseLoss() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant)
        f.channel.beforeRPC = { f.storage.replaceLease(.init(instanceId: "lost", generation: "2")); f.enabled = false }
        await f.drain(); try require(try f.status() == "delivered", "receipt lost after handoff/lease loss")
    }
    static func boundedContextAndWrongSession() async throws {
        let f = try Fixture()
        do { _ = try await f.grant(bytes: Data(repeating: 65, count: CanvasDelivery.maxContextBytes + 1)); throw Failure(message: "oversize allowed") } catch CanvasStorageError.invalid { }
        let grant = try await f.grant(); var wrong = grant.descriptor
        wrong = .init(messageId: "new", destinationSessionId: "other", action: wrong.action, contextHash: wrong.contextHash)
        do { _ = try await f.worker.intent(wrong, binding: f.binding, storage: f.storage); throw Failure(message: "wrong session allowed") } catch CanvasStorageError.authority { }
    }
    static func frozenContextAndExport() async throws {
        let f = try Fixture(), bytes = Data("{\"threads\":[\"original\"]}".utf8)
        let grant = try await f.grant(bytes: bytes); try f.commit(grant)
        _ = try f.storage.putBlob(Data("later comments".utf8), binding: f.binding)
        await f.drain(); try require(f.channel.calls[0].2 == bytes, "looked up latest context")
        let export = try CanvasJSON.parse(f.storage.export(canvasId: "canvas"))
        try require(export["blobs"]?[grant.descriptor.contextHash]?.text == bytes.base64EncodedString(), "missing frozen bytes")
        try require(export["delivery_authorizations"] == nil, "export grants fresh authority")
    }
    static func receiverIdNamespace() throws {
        let a = CanvasDeliveryDescriptor(messageId: "M_A", destinationSessionId: "session", action: "send-comments", contextHash: String(repeating: "a", count: 64))
        let b = CanvasDeliveryDescriptor(messageId: "m.a", destinationSessionId: "session", action: a.action, contextHash: a.contextHash)
        let ids = [CanvasDelivery.receiverID(canvasId: "one", descriptor: a), CanvasDelivery.receiverID(canvasId: "two", descriptor: a), CanvasDelivery.receiverID(canvasId: "one", descriptor: b)]
        try require(Set(ids).count == 3 && ids.allSatisfy { $0.count == 71 && $0.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" } }, "receiver ID lowercase/filter collision")
    }
    // Same generation rule as CanvasAgentDelivery: binding only, endpoint resolved per attempt.
    final class EndpointChannel: CanvasDeliveryChannel {
        var endpoint: String?
        var sent: [String] = []
        let generation = CanvasDestinationGeneration.make(project: "project", agent: "claude", account: nil, conversation: "conversation")
        func destination(sessionId: String) async -> CanvasDeliveryDestination { .init(generation: generation, availability: endpoint == nil ? .offline : .ready) }
        func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome {
            guard let endpoint else { return .unavailable }
            sent.append(endpoint); return .accepted
        }
    }
    static func endpointFixture() throws -> (Fixture, EndpointChannel) {
        let f = try Fixture(), channel = EndpointChannel()
        f.worker = CanvasDelivery(channel: channel, enabled: { [weak f] in f?.enabled == true }); f.storage = try f.open(); return (f, channel)
    }
    static func offlineThenNewAddress() async throws {
        let (f, channel) = try endpointFixture(); let grant = try await f.grant(); try f.commit(grant)
        await f.drain(); try require(try f.status() == "queued" && channel.sent.isEmpty, "offline row left the queue")
        channel.endpoint = "uds:/new-address"; await f.drain(); await f.drain()
        try require(try f.status() == "delivered" && channel.sent == ["uds:/new-address"], "offline then online did not deliver once")
    }
    static func restartWithNewAddressWhileQueued() async throws {
        let (f, channel) = try endpointFixture(); channel.endpoint = "uds:/old"; let grant = try await f.grant(); try f.commit(grant)
        channel.endpoint = "uds:/after-restart"; f.worker = CanvasDelivery(channel: channel, enabled: { f.enabled }); f.storage = try f.open()
        await f.drain(); await f.drain()
        try require(try f.status() == "delivered" && channel.sent == ["uds:/after-restart"], "restart with new address failed or duplicated")
    }
    static func generationIgnoresEndpointButNotBinding() throws {
        let a = CanvasDestinationGeneration.make(project: "p", agent: "claude", account: nil, conversation: "c")
        try require(a == CanvasDestinationGeneration.make(project: "p", agent: "claude", account: nil, conversation: "c"), "unstable generation")
        try require(a != CanvasDestinationGeneration.make(project: "p", agent: "claude", account: nil, conversation: "d"), "repin kept generation")
        try require(a != CanvasDestinationGeneration.make(project: "p", agent: "claude", account: "x", conversation: "c"), "account switch kept generation")
    }
    static func preHandoffUnavailableIsFailedNotUncertain() async throws {
        let f = try Fixture(), grant = try await f.grant(); try f.commit(grant); f.channel.outcome = .unavailable
        await f.drain(); try require(try f.status() == "failed", "pre-handoff unavailable was not failed")
    }
    static let scenarios: [(String, @MainActor () async throws -> Void)] = [
        ("atomicCommitAndAttempt", atomicCommitAndAttempt), ("nativeAuthority", nativeAuthority), ("expiredAndDuplicate", expiredAndDuplicate),
        ("expiredUncommittedIntent", expiredUncommittedIntent), ("repinnedDestination", repinnedDestination), ("unavailableFallback", unavailableFallback), ("busyOfflineResume", busyOfflineResume),
        ("lostAcknowledgment", lostAcknowledgment), ("restartAfterAttempt", restartAfterAttempt), ("restartBeforeAttempt", restartBeforeAttempt),
        ("disablePolicy", disablePolicy), ("receiptAfterLeaseLoss", receiptAfterLeaseLoss), ("boundedContextAndWrongSession", boundedContextAndWrongSession),
        ("frozenContextAndExport", frozenContextAndExport), ("receiverIdNamespace", { try receiverIdNamespace() }),
        ("offlineThenNewAddress", offlineThenNewAddress), ("restartWithNewAddressWhileQueued", restartWithNewAddressWhileQueued),
        ("generationIgnoresEndpointButNotBinding", { try generationIgnoresEndpointButNotBinding() }), ("preHandoffUnavailableIsFailedNotUncertain", preHandoffUnavailableIsFailedNotUncertain)
    ]
}
