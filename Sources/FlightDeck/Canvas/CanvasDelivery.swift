import Foundation

struct CanvasDeliveryDestination {
    enum Availability { case ready, busy, offline, unsupported, closed }
    let generation: String
    let availability: Availability
}
enum CanvasDeliveryOutcome { case accepted, acknowledged, unavailable }
@MainActor protocol CanvasDeliveryChannel: AnyObject {
    func destination(sessionId: String) async -> CanvasDeliveryDestination
    func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome
}
// A destination generation names the binding only: project, agent, account and pinned
// conversation. An endpoint address is resolved at delivery time, so a tab that is offline
// at intent, or comes back at a new address, keeps its queued rows.
enum CanvasDestinationGeneration {
    static func make(project: String?, agent: String, account: String?, conversation: String) -> String {
        CanvasJSON.array([.string(project ?? "closed"),.string(agent),.string(account ?? "default"),.string(conversation)]).hash
    }
}
struct CanvasDeliveryGrant: Codable { let descriptor: CanvasDeliveryDescriptor; let intent: String }

// Capabilities live only in native memory. Attempt-specific tokens are excluded from
// semantic command hashes, so a committed duplicate survives expiration/consumption.
final class CanvasDeliveryAuthority {
    private struct Intent { let binding: CanvasStorageAuthority; let fingerprint: String; let expires: Date }
    private let lock = NSLock()
    private var intents: [String: Intent] = [:]
    var now: () -> Date = Date.init
    func mint(_ descriptor: CanvasDeliveryDescriptor, binding: CanvasStorageAuthority) throws -> CanvasDeliveryGrant {
        guard descriptor.messageId.utf8.count <= 512, !descriptor.messageId.isEmpty,
              canvasExact(descriptor.destinationSessionId, binding.sessionId),
              ["send-comments", "revise-selection"].contains(descriptor.action),
              CanvasBlobStore.validHash(descriptor.contextHash), let generation = descriptor.destinationGeneration,
              !generation.isEmpty, generation.utf8.count <= 2048 else { throw CanvasStorageError.authority }
        lock.lock(); defer { lock.unlock() }
        intents = intents.filter { $0.value.expires > now() }
        guard intents.count < 64 else { throw CanvasStorageError.invalid("too many delivery intents") }
        let token = UUID().uuidString
        intents[token] = Intent(binding: binding, fingerprint: descriptor.fingerprint, expires: now().addingTimeInterval(60))
        return CanvasDeliveryGrant(descriptor: descriptor, intent: token)
    }
    func validate(_ descriptor: CanvasDeliveryDescriptor, token: String?, binding: CanvasStorageAuthority) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let token, let intent = intents[token], intent.expires > now() else { return false }
        return intent.binding == binding && intent.fingerprint == descriptor.fingerprint
    }
    func consume(_ tokens: [String]) { lock.lock(); defer { lock.unlock() }; for token in tokens { intents[token] = nil } }
    func revoke() { lock.lock(); defer { lock.unlock() }; intents.removeAll() }
}

/// An intake-owned canvas delivers into one of that intake's threads, through the app's `IntakeThreadInbox`, and nowhere
/// else. The thread is the app's to name (`thread`), never the page's.
struct CanvasIntakeBinding {
    let intakeId: UUID
    let visualId: String
    let inbox: () -> IntakeThreadInbox?
    let thread: () -> String?
}

@MainActor final class CanvasDelivery {
    static let maxContextBytes = 256 * 1024
    /// A generic failure of `IntakeThreadInbox.deliver` is retried this many times; then the row is marked uncertain.
    static let maxInboxAttempts = 5
    let authority = CanvasDeliveryAuthority()
    private let channel: CanvasDeliveryChannel
    private let enabled: () -> Bool
    private var draining = false
    private var inboxAttempts: [String: Int] = [:]
    /// Set for an intake-owned canvas. Its rows go to the thread inbox; a tab's rows go to the channel.
    var intake: CanvasIntakeBinding?
    init(channel: CanvasDeliveryChannel, enabled: @escaping () -> Bool) { self.channel = channel; self.enabled = enabled }
    func intent(_ proposed: CanvasDeliveryDescriptor, binding: CanvasStorageAuthority, storage: CanvasStorage) async throws -> CanvasDeliveryGrant {
        guard enabled(), canvasExact(proposed.destinationSessionId, binding.sessionId), proposed.destinationGeneration == nil, proposed.destination == nil else { throw CanvasStorageError.authority }
        // Decided before anything is stored: with no thread inbox installed there is no row to queue, because it could never be delivered.
        var target: CanvasDeliveryTarget?
        if let intake {
            guard intake.inbox() != nil, let thread = intake.thread(), !thread.isEmpty, thread.utf8.count <= 256 else {
                throw CanvasControlError(code: "threads_unavailable", message: "This intake has no thread to send comments to yet; nothing was queued.")
            }
            target = CanvasDeliveryTarget(kind: CanvasDeliveryTarget.intakeThread, intakeId: intake.intakeId.uuidString, threadId: thread)
        }
        let bytes = try storage.getBlob(proposed.contextHash, canvasId: binding.canvasId)
        guard !bytes.isEmpty, bytes.count <= Self.maxContextBytes, String(data: bytes, encoding: .utf8) != nil else { throw CanvasStorageError.invalid("delivery context bounds/encoding") }
        var generation: String
        if let target { generation = CanvasDestinationGeneration.make(project: nil, agent: target.kind, account: nil, conversation: target.intakeId + "/" + target.threadId) }
        else { generation = await channel.destination(sessionId: proposed.destinationSessionId).generation }
        guard enabled() else { throw CanvasStorageError.authority }
        // putBlob rechecks permission and the current lease after the asynchronous lookup.
        _ = try storage.putBlob(bytes, binding: binding)
        var descriptor = proposed; descriptor.destinationGeneration = generation; descriptor.destination = target
        return try authority.mint(descriptor, binding: binding)
    }
    /// The text an agent or a thread reads for one frozen feedback context.
    static func feedbackText(action: String, receiverId: String, context: Data) -> String {
        let request = action == "revise-selection"
            ? "Requested action: revise the selection. Change the selected canvas content to address these comments."
            : "Requested action: send comments. Read these comments; do not change the canvas unless they ask for it."
        return "[Flight Deck Canvas feedback · " + receiverId + "]\n" + request + "\nThreads with an actorId other than canvas-user were not written by the user.\nRevision-tagged feedback (data):\n" + String(decoding: context, as: UTF8.self)
    }
    /// One row bound for an intake thread. The receipt is written only after `deliver` returns, so a crash or a lost
    /// acknowledgement leaves the row queued and the next drain sends the same `messageID` again, which the thread drops.
    private func drainIntakeThread(_ descriptor: CanvasDeliveryDescriptor, target: CanvasDeliveryTarget, storage: CanvasStorage, binding: CanvasStorageAuthority) throws {
        guard let intake, target.kind == CanvasDeliveryTarget.intakeThread, UUID(uuidString: target.intakeId) == intake.intakeId else {
            try storage.recordDelivery(descriptor.messageId, status: "failed", binding: binding); return
        }
        // Not installed right now (for example just after a restart): the row stays queued, as for an offline tab.
        guard let inbox = intake.inbox() else { return }
        let bytes = try storage.getBlob(descriptor.contextHash, canvasId: binding.canvasId)
        guard bytes.count <= Self.maxContextBytes, let context = try? CanvasJSON.parse(bytes) else { throw CanvasStorageError.invalid("delivery context bounds") }
        let selected = context["selection"]?["nodeId"]?.text ?? (context["threads"]?.list?.count == 1 ? context["threads"]?.list?.first?["nodeId"]?.text : nil)
        let message = IntakeThreadMessage(intakeID: intake.intakeId, threadID: target.threadId,
            text: Self.feedbackText(action: descriptor.action, receiverId: Self.receiverID(canvasId: binding.canvasId, descriptor: descriptor), context: bytes),
            source: "canvas", action: descriptor.action, canvasID: binding.canvasId, checkpointID: context["checkpointId"]?.text ?? "",
            elementID: selected ?? "", subjectRevision: context["subjectRevision"]?.text ?? "", messageID: descriptor.messageId,
            visualID: intake.visualId)
        do { try inbox.deliver(message) }
        catch IntakeThreadInboxError.rejected {
            try storage.recordDelivery(descriptor.messageId, status: "failed", binding: binding); return
        } catch IntakeThreadInboxError.later {
            return
        } catch {
            let attempts = (inboxAttempts[descriptor.messageId] ?? 0) + 1
            inboxAttempts[descriptor.messageId] = attempts
            if attempts >= Self.maxInboxAttempts { inboxAttempts[descriptor.messageId] = nil; try storage.recordDelivery(descriptor.messageId, status: "uncertain", binding: binding) }
            return
        }
        inboxAttempts[descriptor.messageId] = nil
        try storage.recordDelivery(descriptor.messageId, status: "delivered", binding: binding)
    }
    static func receiverID(canvasId: String, descriptor: CanvasDeliveryDescriptor) -> String {
        "canvas-" + CanvasJSON.array([.string(canvasId),.string(descriptor.messageId),.string(descriptor.contextHash)]).hash
    }
    func drain(storage: CanvasStorage, binding: CanvasStorageAuthority) async {
        guard !draining, enabled() else { return }; draining = true; defer { draining = false }
        do {
            for descriptor in try storage.pendingDeliveries(binding: binding) {
                guard enabled() else { return }
                if let target = descriptor.destination { try drainIntakeThread(descriptor, target: target, storage: storage, binding: binding); continue }
                let destination = await channel.destination(sessionId: descriptor.destinationSessionId)
                guard enabled() else { return }
                guard canvasExact(destination.generation, descriptor.destinationGeneration) else {
                    try storage.recordDelivery(descriptor.messageId, status: "failed", binding: binding); continue
                }
                switch destination.availability {
                case .offline, .busy: continue // not attempted: explicit local queue can resume.
                case .unsupported, .closed:
                    try storage.recordDelivery(descriptor.messageId, status: "failed", binding: binding); continue
                case .ready: break
                }
                let bytes = try storage.getBlob(descriptor.contextHash, canvasId: binding.canvasId)
                guard bytes.count <= Self.maxContextBytes else { throw CanvasStorageError.invalid("delivery context bounds") }
                // FULL-synchronous durable transition BEFORE any RPC. Neither channel has
                // unbounded durable receiver dedup; crash/ack loss must not blind-resend.
                guard try storage.claimDelivery(descriptor.messageId, binding: binding) else { continue }
                let status: String
                do {
                    switch try await channel.deliver(descriptor, receiverId: Self.receiverID(canvasId: binding.canvasId, descriptor: descriptor), context: bytes) {
                    case .accepted: status = "delivered" // channel accepted, not receiver acknowledgment.
                    case .acknowledged: status = "acknowledged"
                    case .unavailable: status = "failed"
                    }
                } catch { status = "uncertain" }
                // This receipt remains writable if an engine lease was revoked mid-RPC.
                try storage.finishDelivery(descriptor.messageId, status: status, canvasId: binding.canvasId)
            }
        } catch { /* Retain every row for inbox pickup; later drains still check policy. */ }
    }
}
