import Foundation

enum CanvasStorageError: Error { case invalid(String), authority, lease, conflict, duplicate, missingBlob, database(String) }
func canvasExact(_ a: String?, _ b: String?) -> Bool {
    guard let a = a, let b = b else { return false }; return Array(a.utf16) == Array(b.utf16)
}
struct CanvasEngineLease: Codable, Equatable {
    let instanceId: String; let generation: String
    static func == (a: Self, b: Self) -> Bool { canvasExact(a.instanceId,b.instanceId) && canvasExact(a.generation,b.generation) }
}
struct CanvasStorageAuthority: Equatable {
    let canvasId: String; let documentId: String; let sessionId: String; let lease: CanvasEngineLease
}
/// `journalDigest` is the engine's name for the journal prefix the snapshot stands for; native binds it into the seal (CanvasSnapshotSeal) and never interprets it.
struct CanvasSnapshotRef: Codable { let hash: String; let engineVersion: String; let schemaVersion: Int; var journalDigest: String? = nil }
/// Where a canvas owned by an intake delivers: one of that intake's threads, not a terminal session.
struct CanvasDeliveryTarget: Codable, Equatable {
    static let intakeThread = "intakeThread"
    let kind: String; let intakeId: String; let threadId: String
}
struct CanvasDeliveryDescriptor: Codable {
    let messageId: String; let destinationSessionId: String; let action: String; let contextHash: String
    var destinationGeneration: String? = nil
    /// Absent for a tab's canvas (its destination is `destinationSessionId`). Native fills it for an intake's canvas.
    var destination: CanvasDeliveryTarget? = nil
    // A descriptor with no destination hashes exactly as it did before destinations existed.
    var fingerprint: String {
        var parts: [CanvasJSON] = [.string(messageId),.string(destinationSessionId),.string(action),.string(contextHash),destinationGeneration.map(CanvasJSON.string) ?? .null]
        if let destination { parts.append(.array([.string(destination.kind),.string(destination.intakeId),.string(destination.threadId)])) }
        return CanvasJSON.array(parts).hash
    }
}
struct CanvasCommitAck: Codable, Equatable { let firstSeq: Int64; let lastSeq: Int64; let duplicate: Bool }
struct CanvasStoredEvent { let seq: Int64; let body: Data }
/// `sealed` is true only when the snapshot's seal verified on this load (CanvasStorage.load); the engine replays the whole journal otherwise.
struct CanvasRecoveryBundle { let lastSeq: Int64; let snapshot: (throughSeq: Int64, ref: CanvasSnapshotRef, sealed: Bool)?; let events: [CanvasStoredEvent] }
struct CanvasAppendRequest {
    let canvasId: String; let lease: CanvasEngineLease; let requestId: String; let command: CanvasJSON
    let requestHash: String; let expectedSeq: Int64; let events: [CanvasJSON]
    let snapshot: CanvasSnapshotRef?; let blobRefs: [String]; let deliveries: [CanvasDeliveryDescriptor]; let deliveryIntents: [String]
    // Transport version belongs to the bridge wrapper, not the Task1 semantic AppendRequest.
    init(data: Data) throws {
        let v = try CanvasJSON.parse(data)
        guard case .object(let fields) = v, Set(fields.map { $0.0 }).subtracting(["deliveryIntents"]) == Set(["canvasId","lease","requestId","command","requestHash","expectedSeq","events","snapshot","blobRefs","deliveries"]) else { throw CanvasStorageError.invalid("append envelope fields") }
        func text(_ v: CanvasJSON?, _ key: String) throws -> String { guard let s = v?.text, !s.isEmpty, s.utf8.count <= 512 else { throw CanvasStorageError.invalid(key) }; return s }
        canvasId = try text(v["canvasId"], "canvasId"); requestId = try text(v["requestId"], "requestId")
        lease = CanvasEngineLease(instanceId: try text(v["lease"]?["instanceId"], "instanceId"), generation: try text(v["lease"]?["generation"], "generation"))
        guard let c = v["command"], let seq = v["expectedSeq"]?.integer, let es = v["events"]?.list, !es.isEmpty, es.count <= 256, let refs = v["blobRefs"]?.list, refs.count <= 1024, let ds = v["deliveries"]?.list, ds.count <= 64 else { throw CanvasStorageError.invalid("append fields") }
        command = c; expectedSeq = seq; requestHash = try text(v["requestHash"], "requestHash")
        events = try es.map { guard let b = $0["body"] else { throw CanvasStorageError.invalid("body") }; return b }
        blobRefs = try refs.map { try text($0, "blobRef") }
        guard let snap = v["snapshot"] else { throw CanvasStorageError.invalid("snapshot") }
        if snap.isNull { snapshot = nil } else { snapshot = try JSONDecoder().decode(CanvasSnapshotRef.self, from: snap.data); guard snapshot!.schemaVersion == 1, !snapshot!.engineVersion.isEmpty, snapshot!.engineVersion.utf8.count <= 128, snapshot!.journalDigest.map(CanvasBlobStore.validHash) ?? true else { throw CanvasStorageError.invalid("snapshot version") } }
        let tokens = v["deliveryIntents"]?.list ?? []
        guard tokens.count <= 64, v["deliveryIntents"] == nil || v["deliveryIntents"]?.list != nil else { throw CanvasStorageError.invalid("delivery intents") }
        deliveryIntents = try tokens.map { try text($0, "delivery intent") }
        deliveries = try ds.map { try JSONDecoder().decode(CanvasDeliveryDescriptor.self, from: $0.data) }
        guard CanvasBlobStore.validHash(requestHash), blobRefs.allSatisfy(CanvasBlobStore.validHash) else { throw CanvasStorageError.invalid("hash") }
    }
}

extension CanvasRecoveryBundle {
    // Encode opaque event bodies as JSON values, never Codable Data's base64 representation.
    func wireData() throws -> Data {
        let snapshotJSON: CanvasJSON
        if let snapshot = snapshot {
            // An unsealed snapshot has exactly the shape it always had; only a verified seal adds a field.
            snapshotJSON = .object([("throughSeq",.number(Double(snapshot.throughSeq))), ("ref",try CanvasJSON.parse(JSONEncoder().encode(snapshot.ref)))] + (snapshot.sealed ? [("sealed",.bool(true))] : []))
        } else { snapshotJSON = .null }
        return try CanvasJSON.object([("lastSeq",.number(Double(lastSeq))), ("snapshot",snapshotJSON), ("events",.array(events.map { .object([("seq",.number(Double($0.seq))), ("body",try CanvasJSON.parse($0.body))]) }))]).data
    }
}
