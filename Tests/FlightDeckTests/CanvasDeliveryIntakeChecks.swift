import Foundation
#if canImport(FlightDeck)
@testable import FlightDeck
#endif

// Delivery of an intake canvas's comments to the intake's thread. Foundation only, fake receiver: these show what the canvas
// side does around `IntakeThreadInbox.deliver`. They cannot show that a real receiver (P1's ThreadRunner) drops a repeated
// messageID, which is what makes a retry safe; the fixture receiver below stands in for that, and says so.
@MainActor enum CanvasDeliveryIntakeChecks {
    typealias Failure = CanvasDeliveryChecks.Failure
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws { try CanvasDeliveryChecks.require(try condition(), message) }
    static let intake = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    /// Fixture receiver. Like the real one it keeps what it has accepted by messageID, so a repeat is not a second message.
    final class Receiver: IntakeThreadInbox {
        var seen: [String: IntakeThreadMessage] = [:]
        var calls: [IntakeThreadMessage] = []
        var failures: [Error] = []
        var beforeAccept: ((IntakeThreadMessage) throws -> Void)?
        func deliver(_ m: IntakeThreadMessage) throws {
            calls.append(m)
            try beforeAccept?(m)
            if !failures.isEmpty { throw failures.removeFirst() }
            seen[m.messageID] = m
        }
    }
    static func fixture(receiver: Receiver?, thread: String? = "thread-1") throws -> CanvasDeliveryChecks.Fixture {
        let f = try CanvasDeliveryChecks.Fixture()
        f.worker.intake = CanvasIntakeBinding(intakeId: intake, visualId: "pairing", inbox: { receiver }, thread: { thread })
        return f
    }
    static let context = Data(#"{"schemaVersion":1,"canvasId":"canvas","subjectRevision":"rev-9","checkpointId":"pairing-r2","selection":{"nodeId":"title","subjectRevision":"rev-9"},"threads":[],"action":"revise-selection"}"#.utf8)
    static func commit(_ f: CanvasDeliveryChecks.Fixture, id: String = "message") async throws -> CanvasDeliveryGrant {
        let grant = try await f.grant(id, bytes: context); try f.commit(grant); return grant
    }
    static func threadsUnavailableNeverQueues() async throws {
        for (receiver, thread) in [(nil as Receiver?, "thread-1" as String?), (Receiver(), nil)] {
            let f = try fixture(receiver: receiver, thread: thread)
            do { _ = try await f.grant(bytes: context); throw Failure(message: "granted with nothing to deliver to") }
            catch let error as CanvasControlError { try require(error.code == "threads_unavailable", "wrong code \(error.code)") }
            try require(try f.storage.pendingDeliveries(binding: f.binding).isEmpty, "a row that could never be delivered was queued")
            try require(try f.storage.load(canvasId: "canvas").lastSeq == 0, "journal changed")
            try require(f.channel.calls.isEmpty, "a tab channel was used for an intake canvas")
        }
    }
    static func grantNamesTheThreadAndPageCannot() async throws {
        let f = try fixture(receiver: Receiver()), grant = try await f.grant(bytes: context)
        try require(grant.descriptor.destination == CanvasDeliveryTarget(kind: "intakeThread", intakeId: intake.uuidString, threadId: "thread-1"), "destination not the intake thread")
        try require(grant.descriptor.destinationGeneration != nil, "no generation")
        let hash = try f.storage.putBlob(context, binding: f.binding)
        do {
            _ = try await f.worker.intent(.init(messageId: "m", destinationSessionId: "session", action: "send-comments", contextHash: hash, destination: .init(kind: "intakeThread", intakeId: intake.uuidString, threadId: "elsewhere")), binding: f.binding, storage: f.storage)
            throw Failure(message: "the page chose a thread")
        } catch is CanvasStorageError {}
        // A tab's canvas cannot be pointed at an intake thread either.
        let tab = try CanvasDeliveryChecks.Fixture(), tabHash = try tab.storage.putBlob(context, binding: tab.binding)
        do {
            _ = try await tab.worker.intent(.init(messageId: "m", destinationSessionId: "session", action: "send-comments", contextHash: tabHash, destination: .init(kind: "intakeThread", intakeId: intake.uuidString, threadId: "t")), binding: tab.binding, storage: tab.storage)
            throw Failure(message: "a tab canvas named an intake thread")
        } catch is CanvasStorageError {}
        // A forged descriptor cannot back an outbox row.
        var forged = grant.descriptor; forged.destination = .init(kind: "intakeThread", intakeId: intake.uuidString, threadId: "other")
        try CanvasDeliveryChecks.refuses { _ = try f.storage.append(f.request(CanvasDeliveryGrant(descriptor: forged, intent: grant.intent)), binding: f.binding) }
    }
    static func receiptOnlyAfterDeliverSucceeds() async throws {
        let receiver = Receiver(), f = try fixture(receiver: receiver); let grant = try await commit(f)
        var statusInsideDeliver: String?
        receiver.beforeAccept = { _ in statusInsideDeliver = try? f.status() }
        await f.drain()
        try require(statusInsideDeliver == "queued", "a receipt was recorded before deliver returned (status was \(statusInsideDeliver ?? "nil"))")
        try require(try f.status() == "delivered", "no receipt after success"); try require(receiver.calls.count == 1, "wrong count")
        let m = receiver.calls[0]
        try require(m.intakeID == intake && m.threadID == "thread-1" && m.source == "canvas" && m.action == "send-comments" && m.canvasID == "canvas", "identity fields")
        try require(m.checkpointID == "pairing-r2" && m.elementID == "title" && m.subjectRevision == "rev-9" && m.messageID == grant.descriptor.messageId, "context fields \(m)")
        try require(m.text.contains("Requested action: send comments") && m.text.contains("pairing-r2"), "text")
        await f.drain(); try require(receiver.calls.count == 1, "a delivered row was sent again")
    }
    static func failureLeavesNoReceiptAndRetriesTheSameMessage() async throws {
        let receiver = Receiver(), f = try fixture(receiver: receiver); let grant = try await commit(f)
        receiver.failures = [Failure(message: "queue locked")]
        await f.drain(); try require(try f.status() == "queued", "a failed handoff changed the receipt")
        await f.drain(); try require(try f.status() == "delivered", "retry did not deliver")
        try require(receiver.calls.map(\.messageID) == [grant.descriptor.messageId, grant.descriptor.messageId], "retry used a different messageID")
        try require(receiver.seen.count == 1, "receiver saw two messages")
    }
    static func lostAcknowledgmentRedeliversTheSameMessageID() async throws {
        let receiver = Receiver(), f = try fixture(receiver: receiver); let grant = try await commit(f)
        // The receiver accepts, then the engine lease is lost before the receipt can be written.
        receiver.beforeAccept = { _ in f.storage.replaceLease(.init(instanceId: "engine-2", generation: "2")) }
        await f.drain()
        try require(receiver.seen.count == 1, "not accepted")
        receiver.beforeAccept = nil
        let renewed = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "engine-2", generation: "2"))
        try require(try f.storage.deliveryStatus(grant.descriptor.messageId, canvasId: "canvas") == "queued", "receipt written without a lease")
        await f.worker.drain(storage: f.storage, binding: renewed)
        try require(try f.storage.deliveryStatus(grant.descriptor.messageId, canvasId: "canvas") == "delivered", "no receipt after the retry")
        try require(receiver.calls.count == 2 && Set(receiver.calls.map(\.messageID)).count == 1 && receiver.seen.count == 1, "retry was not the same message")
    }
    static func aRejectionIsFinalAndRepeatedFailuresBecomeUncertain() async throws {
        let rejecting = Receiver(), f = try fixture(receiver: rejecting); _ = try await commit(f)
        rejecting.failures = [IntakeThreadInboxError.rejected("thread closed")]
        await f.drain(); try require(try f.status() == "failed", "a rejection was not final")
        await f.drain(); try require(rejecting.calls.count == 1, "a rejected row was retried")
        let flaky = Receiver(), g = try fixture(receiver: flaky); _ = try await commit(g)
        flaky.failures = Array(repeating: Failure(message: "down"), count: CanvasDelivery.maxInboxAttempts + 2)
        for _ in 0..<CanvasDelivery.maxInboxAttempts { try require(try g.status() == "queued", "gave up early"); await g.drain() }
        try require(try g.status() == "uncertain", "never stopped retrying")
        await g.drain(); try require(flaky.calls.count == CanvasDelivery.maxInboxAttempts, "an uncertain row was sent again")
    }
    static func rowStaysQueuedWhileNoInboxIsInstalled() async throws {
        let receiver = Receiver(); var installed: Receiver? = receiver
        let f = try CanvasDeliveryChecks.Fixture()
        f.worker.intake = CanvasIntakeBinding(intakeId: intake, visualId: "pairing", inbox: { installed }, thread: { "thread-1" })
        _ = try await commit(f)
        installed = nil
        await f.drain(); try require(try f.status() == "queued" && receiver.calls.isEmpty, "queued row was dropped or sent with no inbox")
        installed = receiver
        await f.drain(); try require(try f.status() == "delivered" && receiver.calls.count == 1, "did not resume once an inbox was installed")
    }
    static func tabDescriptorsHashAsBefore() throws {
        let d = CanvasDeliveryDescriptor(messageId: "m", destinationSessionId: "s", action: "send-comments", contextHash: String(repeating: "a", count: 64), destinationGeneration: "g")
        let old = CanvasJSON.array([.string("m"), .string("s"), .string("send-comments"), .string(String(repeating: "a", count: 64)), .string("g")]).hash
        try require(d.fingerprint == old, "a descriptor with no destination hashes differently than before")
        var named = d; named.destination = .init(kind: "intakeThread", intakeId: "i", threadId: "t")
        try require(named.fingerprint != old, "the destination is not in the fingerprint")
        let decoded = try JSONDecoder().decode(CanvasDeliveryDescriptor.self, from: Data(#"{"messageId":"m","destinationSessionId":"s","action":"send-comments","contextHash":"x"}"#.utf8))
        try require(decoded.destination == nil, "an old stored descriptor did not decode")
        try require(!String(decoding: try JSONEncoder().encode(d), as: UTF8.self).contains("destination\""), "a tab descriptor encodes a destination key")
    }
    static let scenarios: [(String, @MainActor () async throws -> Void)] = [
        ("threadsUnavailableNeverQueues", threadsUnavailableNeverQueues), ("grantNamesTheThreadAndPageCannot", grantNamesTheThreadAndPageCannot),
        ("receiptOnlyAfterDeliverSucceeds", receiptOnlyAfterDeliverSucceeds), ("failureLeavesNoReceiptAndRetriesTheSameMessage", failureLeavesNoReceiptAndRetriesTheSameMessage),
        ("lostAcknowledgmentRedeliversTheSameMessageID", lostAcknowledgmentRedeliversTheSameMessageID), ("aRejectionIsFinalAndRepeatedFailuresBecomeUncertain", aRejectionIsFinalAndRepeatedFailuresBecomeUncertain),
        ("rowStaysQueuedWhileNoInboxIsInstalled", rowStaysQueuedWhileNoInboxIsInstalled), ("tabDescriptorsHashAsBefore", { try tabDescriptorsHashAsBefore() }),
    ]
}
