import Foundation
import SQLite3

// Native storage never decodes a document. A per-canvas lock covers authorization, lease
// replacement and COMMIT, so a revoked callback cannot finish an in-flight append.
final class CanvasStorage: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var database: OpaquePointer?
    private let blobs: CanvasBlobStore
    private var authority: CanvasStorageAuthority
    private let canRead: () -> Bool
    private let canWrite: () -> Bool
    private let authorizeDelivery: (CanvasDeliveryDescriptor) -> Bool
    /// Seals snapshots on authorized appends and verifies them on load. Without one, no snapshot is ever sealed and recovery always replays in full.
    private let sealer: CanvasSnapshotSealer?
    var validateDeliveryIntent: ((CanvasDeliveryDescriptor, String?, CanvasStorageAuthority) -> Bool)?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    // Tests can fail a statement inside the transaction to prove all records roll back.
    var beforeCommit: (() throws -> Void)?
    init(root: URL, authority: CanvasStorageAuthority, canRead: @escaping () -> Bool, canWrite: @escaping () -> Bool, authorizeDelivery: @escaping (CanvasDeliveryDescriptor) -> Bool = { _ in false }, sealer: CanvasSnapshotSealer? = nil) throws {
        self.sealer = sealer; self.authority = authority; self.canRead = canRead; self.canWrite = canWrite; self.authorizeDelivery = authorizeDelivery
        blobs = try CanvasBlobStore(root: root.appendingPathComponent("blobs", isDirectory: true))
        let url = root.appendingPathComponent("journal.sqlite")
        guard !((try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false) else { throw CanvasStorageError.invalid("database symlink") }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw CanvasStorageError.database("open") }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sqlite3_busy_timeout(database, 5000)
            let version = try query("PRAGMA user_version").first?.first?.integer ?? -1
            guard (0...3).contains(version) else { throw CanvasStorageError.invalid("unknown database schema") }
            try execute("PRAGMA journal_mode=WAL"); try execute("PRAGMA synchronous=FULL"); try execute("PRAGMA foreign_keys=ON")
            if version == 0 {
                // A version-zero existing database is not silently treated as an empty canvas.
                guard try query("SELECT name FROM sqlite_master WHERE type='table'").isEmpty else { throw CanvasStorageError.invalid("unversioned database") }
                try execute("BEGIN IMMEDIATE")
                do {
                    try execute("CREATE TABLE identity(canvas TEXT NOT NULL, document TEXT NOT NULL, session TEXT NOT NULL)")
                    try execute("INSERT INTO identity VALUES(?,?,?)", [.text(authority.canvasId), .text(authority.documentId), .text(authority.sessionId)])
                    try execute("CREATE TABLE events(seq INTEGER PRIMARY KEY, body BLOB NOT NULL, eventId TEXT NOT NULL UNIQUE)")
                    try execute("CREATE TABLE requests(id TEXT PRIMARY KEY, hash TEXT NOT NULL, firstSeq INTEGER NOT NULL, lastSeq INTEGER NOT NULL, command BLOB NOT NULL)")
                    try execute("CREATE TABLE snapshots(seq INTEGER PRIMARY KEY REFERENCES events(seq), ref BLOB NOT NULL)")
                    try execute("CREATE TABLE refs(hash TEXT PRIMARY KEY)")
                    try execute("CREATE TABLE outbox(id TEXT PRIMARY KEY, seq INTEGER NOT NULL REFERENCES events(seq), descriptor BLOB NOT NULL)")
                    try execute("CREATE TABLE receipts(id TEXT PRIMARY KEY REFERENCES outbox(id), status TEXT NOT NULL CHECK(status IN ('queued','delivered','acknowledged','failed')))")
                    try execute("PRAGMA user_version=1"); try execute("COMMIT")
                } catch { try? execute("ROLLBACK"); throw error }
            }
            let identity = try query("SELECT canvas,document,session FROM identity")
            // Swift String equality normalizes Unicode; accepting equivalent spellings here
            // would rebind a persisted journal to a different exact registered authority.
            guard identity.count == 1,
                  canvasExact(identity[0][0].text, authority.canvasId),
                  canvasExact(identity[0][1].text, authority.documentId),
                  canvasExact(identity[0][2].text, authority.sessionId) else { throw CanvasStorageError.authority }
            guard try query("PRAGMA quick_check").first?.first?.text == "ok" else { throw CanvasStorageError.database("integrity") }
            if version < 2 {
                try execute("BEGIN IMMEDIATE")
                do {
                    try execute("ALTER TABLE receipts RENAME TO receipts_v1")
                    try execute("CREATE TABLE receipts(id TEXT PRIMARY KEY REFERENCES outbox(id), status TEXT NOT NULL CHECK(status IN ('queued','attempting','delivered','acknowledged','failed','uncertain')))")
                    try execute("INSERT INTO receipts SELECT id, CASE WHEN status='queued' THEN 'failed' ELSE status END FROM receipts_v1")
                    try execute("DROP TABLE receipts_v1")
                    // Old/imported descriptors carry no local authorization. Their bytes remain
                    // exportable, but reopening a journal must never manufacture a user click.
                    try execute("CREATE TABLE delivery_authorizations(id TEXT PRIMARY KEY REFERENCES outbox(id))")
                    try execute("PRAGMA user_version=2"); try execute("COMMIT")
                } catch { try? execute("ROLLBACK"); throw error }
            }
            if version < 3 {
                // The seal beside a snapshot (CanvasSnapshotSeal). Rows written before it have none and read as unsealed, so an existing canvas
                // opens exactly as before, by full replay, until its next snapshot is written and sealed.
                try execute("BEGIN IMMEDIATE")
                do {
                    try execute("ALTER TABLE snapshots ADD COLUMN seal TEXT")
                    try execute("PRAGMA user_version=3"); try execute("COMMIT")
                } catch { try? execute("ROLLBACK"); throw error }
            }
            // A prior process may have handed off before dying. No automatic resend.
            try execute("UPDATE receipts SET status='uncertain' WHERE status='attempting'")

        } catch { sqlite3_close(database); database = nil; throw error }
    }
    deinit { sqlite3_close(database) }
    private func synchronized<T>(_ work: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try work() }
    func replaceLease(_ lease: CanvasEngineLease) { synchronized { authority = CanvasStorageAuthority(canvasId: authority.canvasId, documentId: authority.documentId, sessionId: authority.sessionId, lease: lease) } }
    private func checkRead(_ canvasId: String) throws { guard canvasExact(canvasId,authority.canvasId), canRead() else { throw CanvasStorageError.authority } }
    private func checkWrite(_ binding: CanvasStorageAuthority) throws {
        guard canvasExact(binding.canvasId,authority.canvasId), canvasExact(binding.documentId,authority.documentId), canvasExact(binding.sessionId,authority.sessionId), canWrite() else { throw CanvasStorageError.authority }
        guard binding.lease == authority.lease else { throw CanvasStorageError.lease }
    }
    func putBlob(_ bytes: Data, binding: CanvasStorageAuthority) throws -> String { try synchronized { try checkWrite(binding); return try blobs.put(bytes) } }
    func getBlob(_ hash: String, canvasId: String) throws -> Data { try synchronized { try checkRead(canvasId); return try blobs.get(hash) } }
    func append(_ request: CanvasAppendRequest, binding: CanvasStorageAuthority) throws -> CanvasCommitAck { try synchronized {
        try checkWrite(binding)
        guard canvasExact(request.canvasId,binding.canvasId), request.lease == binding.lease else { throw CanvasStorageError.authority }
        guard request.command.hash == request.requestHash else { throw CanvasStorageError.invalid("command fingerprint") }
        try execute("BEGIN IMMEDIATE")
        var committedThrough: Int64?
        do {
            // Authorization and fingerprint precede dedup; CAS and derived records follow it.
            if let old = try query("SELECT hash,firstSeq,lastSeq FROM requests WHERE id=?", [.text(request.requestId)]).first {
                guard old[0].text == request.requestHash else { throw CanvasStorageError.duplicate }
                try execute("COMMIT"); return CanvasCommitAck(firstSeq: old[1].integer!, lastSeq: old[2].integer!, duplicate: true)
            }
            let seq = try lastSequence()
            guard seq == request.expectedSeq, seq <= 9007199254740991 - Int64(request.events.count) else { throw CanvasStorageError.conflict }
            let references = request.blobRefs + (request.snapshot.map { [$0.hash] } ?? []) + request.deliveries.map(\.contextHash)
            for hash in references { _ = try blobs.get(hash) }
            var eventIDs = Set<[UInt16]>()
            for (offset, event) in request.events.enumerated() {
                guard event["schemaVersion"]?.integer == 1, canvasExact(event["canvasId"]?.text,binding.canvasId), canvasExact(event["documentId"]?.text,binding.documentId), canvasExact(event["sessionId"]?.text,binding.sessionId), event["seq"] == nil,
                      let id = event["eventId"]?.text, !id.isEmpty, id.utf8.count <= 512, eventIDs.insert(Array(id.utf16)).inserted else { throw CanvasStorageError.invalid("event envelope") }
                guard ["actorId","scopeId","branchId","baseRevision","revision","transactionId","kind"].allSatisfy({ key in guard let s = event[key]?.text else { return false }; return !s.isEmpty && s.utf8.count <= 512 }), event["payload"] != nil else { throw CanvasStorageError.invalid("event header") }
                guard offset != 0 || canvasExact(id,request.requestId) else { throw CanvasStorageError.invalid("request/event identity") }
                try execute("INSERT INTO events VALUES(?,?,?)", [.integer(seq + Int64(offset) + 1), .blob(event.data), .text(id)])
            }
            let final = seq + Int64(request.events.count)
            if let snapshot = request.snapshot { try execute("INSERT INTO snapshots(seq,ref) VALUES(?,?)", [.integer(final), .blob(try JSONEncoder().encode(snapshot))]) }
            for hash in references { try execute("INSERT OR IGNORE INTO refs VALUES(?)", [.text(hash)]) }
            for (index, delivery) in request.deliveries.enumerated() {
                guard !delivery.messageId.isEmpty, delivery.messageId.utf8.count <= 512, !delivery.destinationSessionId.isEmpty, delivery.destinationSessionId.utf8.count <= 512, ["send-comments","revise-selection"].contains(delivery.action), (validateDeliveryIntent?(delivery, request.deliveryIntents.indices.contains(index) ? request.deliveryIntents[index] : nil, binding) ?? authorizeDelivery(delivery)) else { throw CanvasStorageError.authority }
                try execute("INSERT INTO outbox VALUES(?,?,?)", [.text(delivery.messageId),.integer(final),.blob(try JSONEncoder().encode(delivery))])
                try execute("INSERT INTO delivery_authorizations VALUES(?)", [.text(delivery.messageId)])
                try execute("INSERT INTO receipts VALUES(?,'queued')", [.text(delivery.messageId)])
            }
            try execute("INSERT INTO requests VALUES(?,?,?,?,?)", [.text(request.requestId),.text(request.requestHash),.integer(seq+1),.integer(final),.blob(request.command.data)])
            try beforeCommit?(); try checkWrite(binding); try execute("COMMIT"); committedThrough = final
        } catch { try? execute("ROLLBACK"); throw error }
        // Only now, with the append durable and the storage lock still held (so the lease cannot change in between), is the snapshot sealed, and only
        // if the writer is still authorized. A stale lease, a refused or rolled-back append, a duplicate and a canvas that has been switched off never
        // reach this line with a seal to write. A seal that cannot be written leaves an ordinary unsealed snapshot: recovery replays instead.
        guard let final = committedThrough else { throw CanvasStorageError.conflict }
        if let snapshot = request.snapshot { sealSnapshot(snapshot, through: final, binding: binding) }
        return CanvasCommitAck(firstSeq: final - Int64(request.events.count) + 1, lastSeq: final, duplicate: false)
    } }
    /// Records a snapshot of the journal head WITHOUT appending an event, for an engine that has just validated the whole journal by full replay and wants
    /// the next open to start from a snapshot. It is the same claim an append carries (the engine's reference, naming a blob already stored), crossing the
    /// same authorization (current lease, writes enabled), recorded only if `seq` is still the head, and sealed the same way after it commits.
    func recordSnapshot(_ ref: CanvasSnapshotRef, through seq: Int64, binding: CanvasStorageAuthority) throws { try synchronized {
        try checkWrite(binding)
        guard ref.schemaVersion == 1, !ref.engineVersion.isEmpty, ref.engineVersion.utf8.count <= 128, CanvasBlobStore.validHash(ref.hash), ref.journalDigest.map(CanvasBlobStore.validHash) == true else { throw CanvasStorageError.invalid("snapshot reference") }
        _ = try blobs.get(ref.hash)
        try execute("BEGIN IMMEDIATE")
        do {
            guard seq > 0, try lastSequence() == seq else { throw CanvasStorageError.conflict }
            try execute("INSERT OR REPLACE INTO snapshots(seq,ref) VALUES(?,?)", [.integer(seq), .blob(try JSONEncoder().encode(ref))])
            try execute("INSERT OR IGNORE INTO refs VALUES(?)", [.text(ref.hash)])
            try beforeCommit?(); try checkWrite(binding); try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        sealSnapshot(ref, through: seq, binding: binding)
    } }
    private func seal(for ref: CanvasSnapshotRef, through seq: Int64, canvasId: String, sessionId: String) -> CanvasSnapshotSeal? {
        ref.journalDigest.map { CanvasSnapshotSeal(canvasId: canvasId, sessionId: sessionId, throughSeq: seq, ref: ref, journalDigest: $0) }
    }
    private func sealSnapshot(_ ref: CanvasSnapshotRef, through seq: Int64, binding: CanvasStorageAuthority) {
        guard let sealer, (try? checkWrite(binding)) != nil, let seal = seal(for: ref, through: seq, canvasId: binding.canvasId, sessionId: binding.sessionId), let mac = try? sealer.mac(seal) else { return }
        try? execute("UPDATE snapshots SET seal=? WHERE seq=? AND seal IS NULL", [.text(mac), .integer(seq)])
    }
    // Loading is a read permission, independent of opt-in/write readiness or a live engine.
    // `header` answers the head sequence and latest snapshot reference only; the engine then reads the journal in bounded pages.
    func load(canvasId: String, fullReplay: Bool = false, header: Bool = false) throws -> CanvasRecoveryBundle { try synchronized {
        try checkRead(canvasId); try execute("BEGIN")
        do {
            let seq = try lastSequence()
            var snapshot: (throughSeq: Int64, ref: CanvasSnapshotRef, sealed: Bool)?
            if !fullReplay, let row = try query("SELECT seq,ref,COALESCE(seal,'') FROM snapshots ORDER BY seq DESC LIMIT 1").first {
                guard let refBytes = row[1].bytes ?? row[1].text.map({ Data($0.utf8) }) else { throw CanvasStorageError.invalid("snapshot reference") }
                let ref = try JSONDecoder().decode(CanvasSnapshotRef.self, from: refBytes); _ = try blobs.get(ref.hash)
                // Offered as sealed only if the seal recomputes from this canvas's own identity and the stored reference. The row's seal is never taken at its word.
                let sealed = sealer.map { sealer in seal(for: ref, through: row[0].integer!, canvasId: authority.canvasId, sessionId: authority.sessionId).map { sealer.verifies(row[2].text, for: $0) } ?? false } ?? false
                snapshot = (row[0].integer!, ref, sealed)
            }
            let events = header ? [] : try query("SELECT seq,body FROM events WHERE seq>? ORDER BY seq", [.integer(snapshot?.throughSeq ?? 0)]).map { CanvasStoredEvent(seq: $0[0].integer!, body: $0[1].bytes!) }
            try execute("COMMIT"); return CanvasRecoveryBundle(lastSeq:seq,snapshot:snapshot,events:events)
        } catch { try? execute("ROLLBACK"); throw error }
    } }
    /// One recovery page: committed events after `after`, at most `limit` of them and (past the first) at most `maxBytes` of bodies.
    /// Sizes are read before bodies, so a page never materializes more than it returns.
    static let recoveryPageEvents = 128, recoveryPageBytes = 4 * 1024 * 1024
    func events(canvasId: String, after: Int64, limit: Int, maxBytes: Int = CanvasStorage.recoveryPageBytes) throws -> [CanvasStoredEvent] { try synchronized {
        try checkRead(canvasId)
        guard after >= 0, (1...Self.recoveryPageEvents).contains(limit), maxBytes > 0 else { throw CanvasStorageError.invalid("event page") }
        let sizes = try query("SELECT seq,length(body) FROM events WHERE seq>? ORDER BY seq LIMIT ?", [.integer(after), .integer(Int64(limit))])
        var total: Int64 = 0, last: Int64?
        for row in sizes { let size = row[1].integer!; if last != nil, total + size > Int64(maxBytes) { break }; total += size; last = row[0].integer! }
        guard let last else { return [] }
        return try query("SELECT seq,body FROM events WHERE seq>? AND seq<=? ORDER BY seq", [.integer(after), .integer(last)]).map { CanvasStoredEvent(seq: $0[0].integer!, body: $0[1].bytes!) }
    } }
    func deliveryStatus(_ messageId: String, canvasId: String) throws -> String { try synchronized {
        try checkRead(canvasId); guard let status = try query("SELECT status FROM receipts WHERE id=?", [.text(messageId)]).first?.first?.text else { throw CanvasStorageError.invalid("receipt") }; return status
    } }
    // Native delivery workers call these only after checking current destination policy.
    func pendingDeliveries(binding: CanvasStorageAuthority) throws -> [CanvasDeliveryDescriptor] { try synchronized {
        try checkWrite(binding)
        return try query("SELECT descriptor FROM outbox JOIN receipts ON outbox.id=receipts.id JOIN delivery_authorizations ON outbox.id=delivery_authorizations.id WHERE status='queued' ORDER BY seq").map { try JSONDecoder().decode(CanvasDeliveryDescriptor.self, from: $0[0].bytes!) }
    } }
    func recordDelivery(_ messageId: String, status: String, binding: CanvasStorageAuthority) throws { try synchronized {
        try checkWrite(binding); guard ["queued","attempting","delivered","acknowledged","failed","uncertain"].contains(status), !(try query("SELECT id FROM delivery_authorizations WHERE id=?", [.text(messageId)])).isEmpty else { throw CanvasStorageError.authority }
        try execute("UPDATE receipts SET status=? WHERE id=?", [.text(status),.text(messageId)])
    } }
    func claimDelivery(_ id: String, binding: CanvasStorageAuthority) throws -> Bool { try synchronized {
        try checkWrite(binding)
        try execute("UPDATE receipts SET status='attempting' WHERE id=? AND status='queued' AND id IN (SELECT id FROM delivery_authorizations)", [.text(id)])
        return sqlite3_changes(database) == 1
    } }
    func finishDelivery(_ id: String, status: String, canvasId: String) throws { try synchronized {
        try checkRead(canvasId)
        guard ["delivered", "acknowledged", "failed", "uncertain"].contains(status) else { throw CanvasStorageError.invalid("receipt transition") }
        try execute("UPDATE receipts SET status=? WHERE id=? AND status='attempting'", [.text(status),.text(id)])
    } }
    // Export is self-contained opaque data, including dedup commands/acks and every referenced blob.
    func export(canvasId: String) throws -> Data { try synchronized {
        try checkRead(canvasId); try execute("BEGIN")
        do {
            var tables: [(String, CanvasJSON)] = [("storageVersion",.number(2))]
            for name in ["identity","events","requests","snapshots","refs","outbox","receipts"] {
                // The archive format is unchanged: a seal is meaningful only to the install whose key made it.
                let rows = try query(name == "snapshots" ? "SELECT seq,ref FROM snapshots" : "SELECT * FROM \(name)")
                tables.append((name,.array(rows.map { .array($0.map { v in switch v { case .integer(let i): return .number(Double(i)); case .text(let s): return .string(s); case .blob(let b): return .string(b.base64EncodedString()) } }) })))
            }
            let content = try query("SELECT hash FROM refs").map { row -> (String,CanvasJSON) in let hash = row[0].text!; return (hash,.string(try blobs.get(hash).base64EncodedString())) }
            tables.append(("blobs",.object(content))); try execute("COMMIT"); return CanvasJSON.object(tables).data
        } catch { try? execute("ROLLBACK"); throw error }
    } }
    /// The JSON bytes an inline archive would need, from row and blob sizes alone (no blob is read): what `export` would build, as a bound.
    func archiveEstimate(canvasId: String) throws -> Int { try synchronized {
        try checkRead(canvasId)
        var total = 0
        for (table, columns) in [("events", "length(body)+length(eventId)"), ("requests", "length(id)+length(hash)+length(command)"), ("snapshots", "length(ref)"), ("outbox", "length(id)+length(descriptor)")] {
            total += Int(try query("SELECT COALESCE(SUM(\(columns)),0) FROM \(table)")[0][0].integer ?? 0) * 4 / 3 + 64
        }
        for row in try query("SELECT hash FROM refs") { total += (try blobs.size(of: row[0].text!)) * 4 / 3 + 100 }
        return total
    } }
    /// Streams the archive `export` builds, byte for byte (same tables, order and JSON; rows in insertion order) to `write`, as a consistent prefix of the journal,
    /// without holding the storage lock across blob reads or the sink: rows are read in pages, each under the lock, up to the head sequence taken
    /// first (the journal is append-only, so a later page of the same prefix is the same bytes); references are those present at the end, a superset
    /// of the prefix's, and blobs are immutable and content-addressed, so they are read outside the lock. Memory is one page or one blob at a time.
    @discardableResult
    func exportArchive(canvasId: String, write: (Data) throws -> Void) throws -> (lastSeq: Int64, events: Int, blobs: Int) {
        let head: Int64 = try synchronized { try checkRead(canvasId); return try lastSequence() }
        func page<T>(_ work: () throws -> T) throws -> T { try synchronized { try checkRead(canvasId); return try work() } }
        func cell(_ v: Value) -> CanvasJSON { switch v { case .integer(let i): return .number(Double(i)); case .text(let s): return .string(s); case .blob(let b): return .string(b.base64EncodedString()) } }
        func row(_ values: [Value]) -> String { CanvasJSON.array(values.map(cell)).json }
        func emit(_ text: String) throws { try write(Data(text.utf8)) }
        let pageSize = 64
        try emit(#"{"storageVersion":"# + CanvasJSON.number(2).json)
        try emit(#","identity":["# + (try page { try query("SELECT * FROM identity").map(row).joined(separator: ",") }) + "]")
        var eventCount = 0
        // Keyed tables are paged by their integer keys; the others are small.
        func paged(_ name: String, key: String, select: String, upTo: Int64? = nil) throws {
            try emit(",\"\(name)\":[")
            var after: Int64 = 0, first = true
            while true {
                let rows = try page { try query("SELECT \(select) FROM \(name) WHERE \(key)>? \(upTo.map { "AND \(key)<=\($0)" } ?? "") ORDER BY \(key) LIMIT \(pageSize)", [.integer(after)]) }
                guard let last = rows.last else { break }
                for r in rows { try emit((first ? "" : ",") + row(r)); first = false }
                after = last[0].integer!
                if name == "events" { eventCount += rows.count }
            }
            try emit("]")
        }
        try paged("events", key: "seq", select: "*", upTo: head)
        // requests are keyed by text, so page them by their first sequence, which is unique per request.
        try emit(#","requests":["#)
        var after: Int64 = 0, first = true
        while true {
            let rows = try page { try query("SELECT id,hash,firstSeq,lastSeq,command FROM requests WHERE firstSeq>? AND lastSeq<=? ORDER BY firstSeq LIMIT \(pageSize)", [.integer(after), .integer(head)]) }
            guard let last = rows.last else { break }
            for r in rows { try emit((first ? "" : ",") + row(r)); first = false }
            after = last[2].integer!
        }
        try emit("]")
        try paged("snapshots", key: "seq", select: "seq,ref", upTo: head)
        let refs = try page { try query("SELECT hash FROM refs ORDER BY rowid") }
        try emit(#","refs":["# + refs.map(row).joined(separator: ",") + "]")
        try emit(#","outbox":["# + (try page { try query("SELECT * FROM outbox WHERE seq<=? ORDER BY rowid", [.integer(head)]).map(row).joined(separator: ",") }) + "]")
        try emit(#","receipts":["# + (try page { try query("SELECT * FROM receipts WHERE id IN (SELECT id FROM outbox WHERE seq<=?) ORDER BY rowid", [.integer(head)]).map(row).joined(separator: ",") }) + "]")
        try emit(#","blobs":{"#)
        for (index, r) in refs.enumerated() {
            let hash = r[0].text!, bytes = try blobs.get(hash)
            try emit((index == 0 ? "" : ",") + CanvasJSON.string(hash).json + ":" + CanvasJSON.string(bytes.base64EncodedString()).json)
        }
        try emit("}}")
        return (head, eventCount, refs.count)
    }
    private func lastSequence() throws -> Int64 { try query("SELECT COALESCE(MAX(seq),0) FROM events")[0][0].integer! }
    private enum Value {
        case integer(Int64), text(String), blob(Data)
        var integer: Int64? { if case .integer(let v) = self { return v }; return nil }
        var text: String? { if case .text(let v) = self { return v }; return nil }
        var bytes: Data? { if case .blob(let v) = self { return v }; return nil }
    }
    private func statement(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(database,sql,-1,&stmt,nil) == SQLITE_OK, let result = stmt else { throw CanvasStorageError.database(String(cString: sqlite3_errmsg(database))) }
        for (index,value) in values.enumerated() {
            let code: Int32
            switch value {
            case .integer(let v): code = sqlite3_bind_int64(result,Int32(index+1),v)
            case .text(let v): code = v.withCString { sqlite3_bind_text(result,Int32(index+1),$0,Int32(v.utf8.count),transient) }
            case .blob(let v): code = v.withUnsafeBytes { sqlite3_bind_blob(result,Int32(index+1),$0.baseAddress,Int32(v.count),transient) }
            }
            if code != SQLITE_OK { sqlite3_finalize(result); throw CanvasStorageError.database("bind") }
        }
        return result
    }
    private func execute(_ sql: String, _ values: [Value] = []) throws { let stmt = try statement(sql,values); defer { sqlite3_finalize(stmt) }; let code=sqlite3_step(stmt); guard code == SQLITE_DONE || code == SQLITE_ROW else { throw CanvasStorageError.database(String(cString: sqlite3_errmsg(database))) } }
    private func query(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
        let stmt = try statement(sql,values); defer { sqlite3_finalize(stmt) }; var rows: [[Value]] = []
        while true { let code=sqlite3_step(stmt); if code == SQLITE_DONE { return rows }; guard code == SQLITE_ROW else { throw CanvasStorageError.database("query") }
            var row: [Value] = []
            for c in 0..<sqlite3_column_count(stmt) {
                switch sqlite3_column_type(stmt,c) {
                case SQLITE_INTEGER: row.append(.integer(sqlite3_column_int64(stmt,c)))
                case SQLITE_TEXT: let count=Int(sqlite3_column_bytes(stmt,c)); row.append(.text(String(decoding: UnsafeBufferPointer(start:sqlite3_column_text(stmt,c),count:count),as:UTF8.self)))
                case SQLITE_BLOB: row.append(.blob(Data(bytes:sqlite3_column_blob(stmt,c),count:Int(sqlite3_column_bytes(stmt,c)))))
                default: throw CanvasStorageError.database("unexpected NULL/value")
                }
            }; rows.append(row)
        }
    }
}
