import SQLite3
import XCTest
@testable import FlightDeck

/// A snapshot is a starting state for recovery only while its seal verifies. These tests hold the native half: a seal is made only by an authorized,
/// leased append that has committed, is verified on every load against this canvas's own identity and the stored reference, and is never part of
/// an archive. The engine's half (what it does with `sealed`) is Resources/Canvas/test/snapshot-recovery.test.ts.
final class CanvasSnapshotSealTests: XCTestCase {
    private let binding = CanvasStorageAuthority(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-a", lease: .init(instanceId: "engine-a", generation: "1"))
    private let digest = String(repeating: "ab", count: 32)
    private var cleanup: [URL] = []
    override func tearDown() { cleanup.forEach { try? FileManager.default.removeItem(at: $0) }; cleanup = []; super.tearDown() }
    private func directory() -> URL { let url = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-seal-" + UUID().uuidString); cleanup.append(url); return url }
    private func sealer(_ root: URL, key: String = ".snapshot-seal-key") -> CanvasSnapshotSealer { CanvasSnapshotSealer(keyURL: root.appendingPathComponent(key)) }
    private func storage(_ root: URL, sealer: CanvasSnapshotSealer?, authority: CanvasStorageAuthority? = nil, canWrite: @escaping () -> Bool = { true }) throws -> CanvasStorage {
        try CanvasStorage(root: root.appendingPathComponent("journal"), authority: authority ?? binding, canRead: { true }, canWrite: canWrite, sealer: sealer)
    }
    /// An append of one diagnostic event that names `snapshot` (a blob this call writes), as the engine would on a snapshot interval.
    private func append(_ store: CanvasStorage, id: String = "event-a", seq: Int64 = 0, withSnapshot: Bool = true, binding use: CanvasStorageAuthority? = nil, digest override: String? = nil) throws -> CanvasCommitAck {
        let b = use ?? binding
        let snapshot: String
        if withSnapshot {
            let bytes = Data("snapshot-through-\(seq + 1)".utf8), hash = try store.putBlob(bytes, binding: b)
            snapshot = #"{"hash":""# + hash + #"","engineVersion":"canvas-engine-1","schemaVersion":1,"journalDigest":""# + (override ?? digest) + #""}"#
        } else { snapshot = "null" }
        let command = #"{"eventId":""# + id + #"","value":1}"#
        let hash = try CanvasJSON.parse(Data(command.utf8)).hash
        let request = try CanvasAppendRequest(data: Data("""
        {"canvasId":"canvas-a","lease":{"instanceId":"\(b.lease.instanceId)","generation":"\(b.lease.generation)"},"requestId":"\(id)","command":\(command),"requestHash":"\(hash)","expectedSeq":\(seq),
         "events":[{"body":{"schemaVersion":1,"canvasId":"canvas-a","documentId":"document-a","sessionId":"\(b.sessionId)","eventId":"\(id)","actorId":"actor-a","scopeId":"root","branchId":"main","baseRevision":"r0","revision":"r0","transactionId":"tx","kind":"diagnostic","payload":{"code":"x","explanation":"y"}}}],
         "snapshot":\(snapshot),"blobRefs":[],"deliveries":[]}
        """.utf8))
        return try store.append(request, binding: b)
    }
    private func sql(_ root: URL, _ statement: String) throws {
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("journal/journal.sqlite").path, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 5000)
        XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK, statement)
    }
    private func cell(_ root: URL, _ query: String) -> String? {
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        guard sqlite3_open(root.appendingPathComponent("journal/journal.sqlite").path, &db) == SQLITE_OK else { return nil }
        var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }
    private func loaded(_ store: CanvasStorage) throws -> (throughSeq: Int64, ref: CanvasSnapshotRef, sealed: Bool)? { try store.load(canvasId: "canvas-a").snapshot }

    // -- the seal is made by an authorized, committed, leased append --------------------------------------------------------------
    func testAnAuthorizedLeasedAppendThatCarriesASnapshotIsSealedAndVerifiesOnLoad() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store)
        let snapshot = try XCTUnwrap(loaded(store))
        XCTAssertEqual(snapshot.throughSeq, 1); XCTAssertTrue(snapshot.sealed)
        XCTAssertEqual(snapshot.ref.journalDigest, digest)
        XCTAssertEqual(cell(root, "SELECT length(seal) FROM snapshots"), "64", "a hex HMAC-SHA256 is stored beside the snapshot row")
        // It survives a reopen, which is the only way a seal is ever used.
        let again = try storage(root, sealer: sealer(root))
        XCTAssertTrue(try XCTUnwrap(loaded(again)).sealed)
    }
    func testNoSealWithoutASnapshotWithoutADigestOrWithoutASealer() throws {
        let plain = directory(), a = try storage(plain, sealer: sealer(plain))
        _ = try append(a, withSnapshot: false); XCTAssertNil(try loaded(a))
        XCTAssertNil(cell(plain, "SELECT seq FROM snapshots"), "an append with no snapshot writes no snapshot row, so there is nothing to seal")
        let none = directory(), b = try storage(none, sealer: nil)
        _ = try append(b); XCTAssertFalse(try XCTUnwrap(loaded(b)).sealed); XCTAssertEqual(cell(none, "SELECT count(*) FROM snapshots WHERE seal IS NULL"), "1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: none.appendingPathComponent(".snapshot-seal-key").path), "no sealer, no key made")
        // A reference with no digest (an older engine) is stored as it always was and is never sealed.
        let legacy = directory(), c = try storage(legacy, sealer: sealer(legacy))
        let bytes = Data("old".utf8), hash = try c.putBlob(bytes, binding: binding)
        let command = #"{"eventId":"e","value":1}"#, request = try CanvasAppendRequest(data: Data("""
        {"canvasId":"canvas-a","lease":{"instanceId":"engine-a","generation":"1"},"requestId":"e","command":\(command),"requestHash":"\(try CanvasJSON.parse(Data(command.utf8)).hash)","expectedSeq":0,
         "events":[{"body":{"schemaVersion":1,"canvasId":"canvas-a","documentId":"document-a","sessionId":"session-a","eventId":"e","actorId":"a","scopeId":"root","branchId":"main","baseRevision":"r0","revision":"r0","transactionId":"tx","kind":"diagnostic","payload":{"code":"x","explanation":"y"}}}],
         "snapshot":{"hash":"\(hash)","engineVersion":"canvas-engine-1","schemaVersion":1},"blobRefs":[],"deliveries":[]}
        """.utf8)); _ = try c.append(request, binding: binding)
        XCTAssertFalse(try XCTUnwrap(loaded(c)).sealed)
    }
    func testAStaleLeaseWritesNothingAndSealsNothing() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store, id: "first", withSnapshot: false)
        store.replaceLease(.init(instanceId: "engine-b", generation: "2"))
        let stale = binding
        XCTAssertThrowsError(try append(store, id: "late", seq: 1, binding: stale))
        XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 1, "the stale append did not reach the journal")
        XCTAssertNil(try loaded(store)); XCTAssertNil(cell(root, "SELECT seq FROM snapshots"))
        // The current lease still seals.
        let current = CanvasStorageAuthority(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-a", lease: .init(instanceId: "engine-b", generation: "2"))
        _ = try append(store, id: "now", seq: 1, binding: current); XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed)
    }
    func testAFailedAppendLeavesNoSnapshotRowAndNoSeal() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        store.beforeCommit = { throw CanvasStorageError.invalid("disk-full") }
        XCTAssertThrowsError(try append(store))
        XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 0); XCTAssertNil(try loaded(store)); XCTAssertNil(cell(root, "SELECT seq FROM snapshots"))
        store.beforeCommit = nil
        _ = try append(store); XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed)
    }
    func testAuthorityLostDuringTheAppendCommitsNothingAndSealsNothing() throws {
        let root = directory(); var enabled = true
        let store = try storage(root, sealer: sealer(root), canWrite: { enabled })
        store.beforeCommit = { enabled = false }
        XCTAssertThrowsError(try append(store))
        enabled = true
        XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 0); XCTAssertNil(try loaded(store))
    }
    func testADuplicateRetryNeitherWritesNorChangesASeal() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        let ack = try append(store)
        let seal = cell(root, "SELECT seal FROM snapshots")
        let again = try append(store)
        XCTAssertTrue(again.duplicate); XCTAssertEqual(ack.lastSeq, again.lastSeq)
        XCTAssertEqual(cell(root, "SELECT seal FROM snapshots"), seal); XCTAssertEqual(cell(root, "SELECT count(*) FROM snapshots"), "1")
    }
    func testASealIsBoundToTheCommittedSequenceNotTheRequestedOne() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store, id: "a", withSnapshot: false); _ = try append(store, id: "b", seq: 1)
        XCTAssertEqual(try XCTUnwrap(loaded(store)).throughSeq, 2); XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed)
    }

    // -- verification on load -----------------------------------------------------------------------------------------------------
    func testAnythingElseInTheSealColumnIsNotSealed() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store)
        let good = try XCTUnwrap(cell(root, "SELECT seal FROM snapshots"))
        let flipped = String(good.dropLast()) + (good.last == "0" ? "1" : "0")
        for (name, value) in [("a flipped digit", "'\(flipped)'"), ("NULL (a legacy row)", "NULL"), ("empty", "''"), ("short", "'abcd'"), ("not hex", "'\(String(repeating: "z", count: 64))'"), ("upper case", "'\(good.uppercased())'")] {
            try sql(root, "UPDATE snapshots SET seal=\(value)")
            XCTAssertFalse(try XCTUnwrap(loaded(store)).sealed, name)
        }
        try sql(root, "UPDATE snapshots SET seal='\(good)'"); XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed, "and the original still verifies")
    }
    func testChangingAnyFieldTheSealCoversMakesItFail() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store); _ = try append(store, id: "b", seq: 1, withSnapshot: false)
        let original = try XCTUnwrap(cell(root, "SELECT ref FROM snapshots"))
        func quoted(_ text: String) -> String { text.replacingOccurrences(of: "'", with: "''") }
        func variant(_ name: String, seq: Int64? = nil, _ change: (inout [String: Any]) -> Void = { _ in }) throws {
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any]); change(&fields)
            let ref = String(decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
            try sql(root, "UPDATE snapshots SET ref='\(quoted(ref))'" + (seq.map { ", seq=\($0)" } ?? ""))
            XCTAssertFalse(try XCTUnwrap(loaded(store)).sealed, name)
            try sql(root, "UPDATE snapshots SET ref='\(quoted(original))', seq=1")
        }
        try variant("another journal digest") { $0["journalDigest"] = String(repeating: "cd", count: 32) }
        try variant("another engine version") { $0["engineVersion"] = "canvas-engine-2" }
        try variant("no digest") { $0["journalDigest"] = nil }
        try variant("another schema version") { $0["schemaVersion"] = 2 }
        try variant("another sequence", seq: 2)
        // Another snapshot's bytes under this seal: the blob hash is covered.
        let other = try store.putBlob(Data("other bytes".utf8), binding: binding)
        try variant("another snapshot blob") { $0["hash"] = other }
        XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed, "and the untouched row still verifies")
    }
    func testASealFromAnotherCanvasSessionOrInstallDoesNotVerify() throws {
        // Same reference, same key, another session: a seal cannot be moved between canvases by copying the column.
        let rootA = directory(), a = try storage(rootA, sealer: sealer(rootA)); _ = try append(a)
        let sealA = try XCTUnwrap(cell(rootA, "SELECT seal FROM snapshots"))
        let other = CanvasStorageAuthority(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-b", lease: binding.lease)
        let rootB = directory(), b = try storage(rootB, sealer: sealer(rootB), authority: other)
        _ = try append(b, binding: other)
        XCTAssertTrue(try XCTUnwrap(loaded(b)).sealed)
        let bytesA = try XCTUnwrap(cell(rootA, "SELECT ref FROM snapshots"))
        try sql(rootB, "UPDATE snapshots SET seal='\(sealA)', ref='\(bytesA)'")
        XCTAssertFalse(try XCTUnwrap(loaded(b)).sealed)
        // Another install: the same journal and seal under a different key.
        let moved = try storage(rootA, sealer: sealer(rootA, key: ".another-install-key"))
        XCTAssertFalse(try XCTUnwrap(loaded(moved)).sealed)
        let home = try storage(rootA, sealer: sealer(rootA)); XCTAssertTrue(try XCTUnwrap(loaded(home)).sealed)
    }
    func testWithoutASealerNothingIsEverOfferedAsSealed() throws {
        let root = directory(), sealed = try storage(root, sealer: sealer(root)); _ = try append(sealed)
        let reader = try storage(root, sealer: nil); XCTAssertFalse(try XCTUnwrap(loaded(reader)).sealed)
    }
    func testTheKeyIsPerInstallPrivateAndNotTheExportRecordKey() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root)); _ = try append(store)
        let key = root.appendingPathComponent(".snapshot-seal-key")
        XCTAssertEqual(try Data(contentsOf: key).count, 32)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: key.path)[.posixPermissions] as? Int, 0o600)
        let again = try storage(root, sealer: sealer(root)); XCTAssertTrue(try XCTUnwrap(loaded(again)).sealed, "the key is reused, not remade, on every open")
        XCTAssertNotEqual(key.lastPathComponent, ".record-key")
    }

    // -- the bundle and the archive -----------------------------------------------------------------------------------------------
    func testTheBundleSaysSealedOnlyWhenItIsAndKeepsItsOldShapeOtherwise() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root)); _ = try append(store)
        let wire = try CanvasJSON.parse(store.load(canvasId: "canvas-a").wireData())
        XCTAssertEqual(wire["snapshot"]?["sealed"].map { if case .bool(true) = $0 { return true } else { return false } }, true)
        let plainRoot = directory(), plain = try storage(plainRoot, sealer: nil); _ = try append(plain)
        let plainWire = try CanvasJSON.parse(plain.load(canvasId: "canvas-a").wireData())
        XCTAssertNil(plainWire["snapshot"]?["sealed"], "an unsealed snapshot has no `sealed` key at all")
        XCTAssertNotNil(plainWire["snapshot"]?["ref"]?["hash"])
    }
    func testAnArchiveCarriesNoSealAndKeepsItsFormat() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root)); _ = try append(store)
        let inline = try CanvasJSON.parse(store.export(canvasId: "canvas-a"))
        let row = try XCTUnwrap(inline["snapshots"]?.list?.first?.list)
        XCTAssertEqual(row.count, 2, "seq and ref, as in storageVersion 2")
        var streamed = Data(); try store.exportArchive(canvasId: "canvas-a") { streamed.append($0) }
        XCTAssertEqual(streamed, inline.data, "the streaming archive is still byte for byte the inline one")
        XCTAssertFalse(String(decoding: streamed, as: UTF8.self).contains(try XCTUnwrap(cell(root, "SELECT seal FROM snapshots"))))
    }

    // -- the database ---------------------------------------------------------------------------------------------------------------
    func testAnExistingVersion2DatabaseMigratesAndItsSnapshotsReadAsUnsealed() throws {
        let root = directory()
        // A canvas as the previous build left it: schema version 2, a snapshot row with no seal column.
        let plain = try storage(root, sealer: nil); _ = try append(plain)
        try sql(root, "ALTER TABLE snapshots RENAME TO snapshots_v3; CREATE TABLE snapshots(seq INTEGER PRIMARY KEY REFERENCES events(seq), ref BLOB NOT NULL); INSERT INTO snapshots SELECT seq,ref FROM snapshots_v3; DROP TABLE snapshots_v3; PRAGMA user_version=2;")
        XCTAssertEqual(cell(root, "PRAGMA user_version"), "2")
        let migrated = try storage(root, sealer: sealer(root))
        XCTAssertEqual(cell(root, "PRAGMA user_version"), "3")
        XCTAssertEqual(try XCTUnwrap(loaded(migrated)).throughSeq, 1); XCTAssertFalse(try XCTUnwrap(loaded(migrated)).sealed, "a snapshot written before seals existed is not sealed")
        _ = try append(migrated, id: "b", seq: 1)
        XCTAssertEqual(try XCTUnwrap(loaded(migrated)).throughSeq, 2); XCTAssertTrue(try XCTUnwrap(loaded(migrated)).sealed, "the next snapshot is")
    }
    func testAFutureSchemaVersionIsStillRefused() throws {
        let root = directory(); _ = try storage(root, sealer: nil)
        try sql(root, "PRAGMA user_version=4")
        XCTAssertThrowsError(try storage(root, sealer: nil))
    }

    // -- a snapshot of the head without an event ----------------------------------------------------------------------------------------
    private func reference(_ store: CanvasStorage, bytes: String = "head snapshot", digest value: String? = nil, through b: CanvasStorageAuthority? = nil) throws -> CanvasSnapshotRef {
        CanvasSnapshotRef(hash: try store.putBlob(Data(bytes.utf8), binding: b ?? binding), engineVersion: "canvas-engine-1", schemaVersion: 1, journalDigest: value ?? digest)
    }
    func testASnapshotOfTheHeadIsRecordedAndSealedWithoutAnEvent() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store, withSnapshot: false); _ = try append(store, id: "b", seq: 1, withSnapshot: false)
        try store.recordSnapshot(try reference(store), through: 2, binding: binding)
        let snapshot = try XCTUnwrap(loaded(store))
        XCTAssertEqual(snapshot.throughSeq, 2); XCTAssertTrue(snapshot.sealed); XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 2, "no event was appended")
        XCTAssertEqual(cell(root, "SELECT count(*) FROM refs WHERE hash='\(snapshot.ref.hash)'"), "1", "its blob is a reference, so an archive carries it")
        XCTAssertTrue(try XCTUnwrap(loaded(try storage(root, sealer: sealer(root)))).sealed, "and the seal survives a reopen")
    }
    func testAHeadSnapshotNeedsTheCurrentLeaseTheHeadAndAStoredBlob() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store, withSnapshot: false); _ = try append(store, id: "b", seq: 1, withSnapshot: false)
        let ref = try reference(store)
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 1, binding: binding), "a sequence that is not the head")
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 3, binding: binding), "a sequence beyond it")
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 0, binding: binding))
        XCTAssertThrowsError(try store.recordSnapshot(CanvasSnapshotRef(hash: String(repeating: "0", count: 64), engineVersion: "canvas-engine-1", schemaVersion: 1, journalDigest: digest), through: 2, binding: binding), "a blob that is not stored")
        XCTAssertThrowsError(try store.recordSnapshot(CanvasSnapshotRef(hash: ref.hash, engineVersion: "canvas-engine-1", schemaVersion: 1, journalDigest: nil), through: 2, binding: binding), "no journal digest, so nothing to seal")
        XCTAssertThrowsError(try store.recordSnapshot(CanvasSnapshotRef(hash: ref.hash, engineVersion: "canvas-engine-1", schemaVersion: 2, journalDigest: digest), through: 2, binding: binding))
        XCTAssertNil(try loaded(store)); XCTAssertNil(cell(root, "SELECT seq FROM snapshots"))
        store.replaceLease(.init(instanceId: "engine-b", generation: "2"))
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 2, binding: binding), "a stale lease")
        XCTAssertNil(try loaded(store)); XCTAssertNil(cell(root, "SELECT seq FROM snapshots"))
        let current = CanvasStorageAuthority(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-a", lease: .init(instanceId: "engine-b", generation: "2"))
        try store.recordSnapshot(ref, through: 2, binding: current); XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed)
    }
    func testAHeadSnapshotThatFailsToCommitOrIsWrittenWithWritesOffLeavesNothing() throws {
        let root = directory(); var enabled = true
        let store = try storage(root, sealer: sealer(root), canWrite: { enabled })
        _ = try append(store, withSnapshot: false)
        let ref = try reference(store)
        store.beforeCommit = { throw CanvasStorageError.invalid("disk-full") }
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 1, binding: binding)); XCTAssertNil(cell(root, "SELECT seq FROM snapshots"))
        store.beforeCommit = { enabled = false }
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 1, binding: binding)); enabled = true
        XCTAssertNil(cell(root, "SELECT seq FROM snapshots"), "authority lost before COMMIT rolls it back")
        store.beforeCommit = nil; enabled = false
        XCTAssertThrowsError(try store.recordSnapshot(ref, through: 1, binding: binding), "writes off"); enabled = true
        XCTAssertNil(cell(root, "SELECT seq FROM snapshots"))
    }
    func testAHeadSnapshotReplacesAnUnsealedOneAtTheSameSequenceAndSealsIt() throws {
        let root = directory(), unsealed = try storage(root, sealer: nil)
        _ = try append(unsealed)
        XCTAssertFalse(try XCTUnwrap(loaded(unsealed)).sealed)
        let store = try storage(root, sealer: sealer(root))
        try store.recordSnapshot(try reference(store, bytes: "upgraded"), through: 1, binding: binding)
        XCTAssertTrue(try XCTUnwrap(loaded(store)).sealed); XCTAssertEqual(cell(root, "SELECT count(*) FROM snapshots"), "1")
    }
    func testAHeadSnapshotKeepsTheArchiveFormat() throws {
        let root = directory(), store = try storage(root, sealer: sealer(root))
        _ = try append(store, withSnapshot: false); try store.recordSnapshot(try reference(store), through: 1, binding: binding)
        let inline = try CanvasJSON.parse(store.export(canvasId: "canvas-a"))
        XCTAssertEqual(inline["snapshots"]?.list?.first?.list?.count, 2)
        var streamed = Data(); try store.exportArchive(canvasId: "canvas-a") { streamed.append($0) }; XCTAssertEqual(streamed, inline.data)
    }
}

