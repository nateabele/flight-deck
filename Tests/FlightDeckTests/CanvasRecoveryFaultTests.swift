import XCTest
import FleetKit
@testable import FlightDeck

/// Task 11, native half: faults at the storage and controller boundaries, on real SQLite and the real delivery worker. The engine's
/// semantics are TypeScript's and are covered in Resources/Canvas/acceptance and the WebKit harness; this class proves that what
/// Swift stores, refuses and exports survives the same faults.
@MainActor
final class CanvasRecoveryFaultTests: XCTestCase {
    private nonisolated var binding: CanvasStorageAuthority { .init(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-a", lease: .init(instanceId: "engine-a", generation: "1")) }
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("canvas-fault-" + UUID().uuidString) }
    private nonisolated func event(_ id: String, kind: String = "mutation", payload: CanvasJSON = .null) -> CanvasJSON {
        .object([("schemaVersion", .number(1)), ("canvasId", .string("canvas-a")), ("documentId", .string("document-a")), ("sessionId", .string("session-a")), ("eventId", .string(id)), ("actorId", .string("actor")), ("scopeId", .string("root")), ("branchId", .string("main")), ("baseRevision", .string("r0")), ("revision", .string("r1")), ("transactionId", .string(id)), ("kind", .string(kind)), ("payload", payload)])
    }
    /// One request, one event. `command` is what the engine fingerprints; the storage only checks that its hash matches.
    private nonisolated func request(_ id: String, seq: Int64, lease: CanvasEngineLease? = nil, refs: [String] = [], snapshot: String? = nil, payload: CanvasJSON = .null) throws -> CanvasAppendRequest {
        let command = CanvasJSON.object([("eventId", .string(id)), ("value", .number(1))])
        return try CanvasAppendRequest(data: CanvasJSON.object([("canvasId", .string("canvas-a")), ("lease", try CanvasJSON.parse(JSONEncoder().encode(lease ?? binding.lease))), ("requestId", .string(id)), ("command", command), ("requestHash", .string(command.hash)),
            ("expectedSeq", .number(Double(seq))), ("events", .array([.object([("body", event(id, payload: payload))])])),
            ("snapshot", snapshot.map { CanvasJSON.object([("hash", .string($0)), ("engineVersion", .string("canvas-engine-1")), ("schemaVersion", .number(1))]) } ?? CanvasJSON.null),
            ("blobRefs", .array(refs.map(CanvasJSON.string))), ("deliveries", .array([]))]).data)
    }
    private func isLease(_ error: Error) -> Bool { if case .lease? = error as? CanvasStorageError { return true }; return false }
    private func open(_ url: URL, canWrite: @escaping () -> Bool = { true }) throws -> CanvasStorage {
        try CanvasStorage(root: url, authority: binding, canRead: { true }, canWrite: canWrite)
    }

    // MARK: crash before append, after commit, during engine replacement

    func testCrashBeforeCommitRollsBackEverythingAndTheRetryCommitsOnceWithTheNormalAcknowledgment() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try open(url), blob = try store.putBlob(Data("pinned".utf8), binding: binding)
        let r = try request("e1", seq: 0, refs: [blob])
        store.beforeCommit = { throw CanvasStorageError.invalid("crash-before-commit") }
        XCTAssertThrowsError(try store.append(r, binding: binding))
        let after = try store.load(canvasId: "canvas-a")
        XCTAssertEqual(after.lastSeq, 0, "a crash before COMMIT left an event"); XCTAssertTrue(after.events.isEmpty)
        XCTAssertFalse(String(decoding: try store.export(canvasId: "canvas-a"), as: UTF8.self).contains("\"e1\""), "the request index kept a rolled-back request")
        store.beforeCommit = nil
        XCTAssertEqual(try store.append(r, binding: binding), CanvasCommitAck(firstSeq: 1, lastSeq: 1, duplicate: false))
    }
    func testCrashAfterCommitBeforeAcknowledgmentAcrossARestartReturnsTheOriginalAcknowledgmentAndAppendsNothing() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        var store: CanvasStorage? = try open(url)
        let first = try request("e1", seq: 0), second = try request("e2", seq: 1)
        let original = try store!.append(first, binding: binding)          // durable; the acknowledgment is "lost" here
        _ = try store!.append(second, binding: binding)                    // later work moves the sequence on
        store = nil                                                        // the process dies; only the files survive
        let reopened = try open(url)
        let retry = try reopened.append(first, binding: binding)
        XCTAssertEqual(retry, CanvasCommitAck(firstSeq: original.firstSeq, lastSeq: original.lastSeq, duplicate: true), "the retry did not get the original acknowledgment")
        XCTAssertEqual(try reopened.load(canvasId: "canvas-a").lastSeq, 2, "the retry appended")
        // A request ID reused for different content is refused, never answered with the old acknowledgment.
        let altered = try CanvasAppendRequest(data: CanvasJSON.object([("canvasId", .string("canvas-a")), ("lease", try CanvasJSON.parse(JSONEncoder().encode(binding.lease))), ("requestId", .string("e1")), ("command", CanvasJSON.object([("eventId", .string("e1")), ("value", .number(2))])),
            ("requestHash", .string(CanvasJSON.object([("eventId", .string("e1")), ("value", .number(2))]).hash)), ("expectedSeq", .number(2)), ("events", .array([.object([("body", event("e1"))])])), ("snapshot", .null), ("blobRefs", .array([])), ("deliveries", .array([]))]).data)
        XCTAssertThrowsError(try reopened.append(altered, binding: binding))
    }
    func testEngineReplacementBetweenTheWritesAndTheCommitIsRefusedAndRollsBack() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try open(url)
        // The replacement lands after the engine's append passed its first authority check and before COMMIT.
        store.beforeCommit = { store.replaceLease(.init(instanceId: "engine-b", generation: "2")) }
        XCTAssertThrowsError(try store.append(try request("e1", seq: 0), binding: binding)) { XCTAssertTrue(self.isLease($0), "expected a lease refusal, got \($0)") }
        let newBinding = CanvasStorageAuthority(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-a", lease: .init(instanceId: "engine-b", generation: "2"))
        XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 0, "the replaced engine's append committed")
        store.beforeCommit = nil
        XCTAssertEqual(try store.append(try request("e1", seq: 0, lease: newBinding.lease), binding: newBinding).firstSeq, 1, "the new engine could not retry")
    }

    // MARK: stale leases, old callbacks, competing writers

    func testAStaleLeaseCannotAppendWriteABlobOrReadAfterDisableAndOldCallbacksHaveNoStanding() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        var enabled = true
        let store = try open(url, canWrite: { enabled })
        _ = try store.append(try request("e1", seq: 0), binding: binding)
        store.replaceLease(.init(instanceId: "engine-b", generation: "2"))
        XCTAssertThrowsError(try store.append(try request("e2", seq: 1), binding: binding)) { XCTAssertTrue(self.isLease($0), "expected a lease refusal, got \($0)") }
        XCTAssertThrowsError(try store.putBlob(Data("late".utf8), binding: binding)) { XCTAssertTrue(self.isLease($0), "expected a lease refusal, got \($0)") }
        // The old engine's retry of an already-committed request is also refused (authorization precedes dedup).
        XCTAssertThrowsError(try store.append(try request("e1", seq: 0), binding: binding))
        XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 1, "a stale lease reached the journal")
        let current = CanvasStorageAuthority(canvasId: "canvas-a", documentId: "document-a", sessionId: "session-a", lease: .init(instanceId: "engine-b", generation: "2"))
        enabled = false
        XCTAssertThrowsError(try store.append(try request("e2", seq: 1, lease: current.lease), binding: current), "a write while Canvas is off")
        XCTAssertEqual(try store.load(canvasId: "canvas-a").lastSeq, 1, "read stays available while writes are off")
    }
    func testTwoWritersOnOneJournalNeverBothCommitTheSameBase() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let a = try open(url), b = try open(url)               // two views' worth of storage over one folder
        let ra = try request("from-a", seq: 0), rb = try request("from-b", seq: 0)
        let results = Locked<[Result<CanvasCommitAck, Error>]>([])
        let group = DispatchGroup(), authority = binding
        for (store, r) in [(a, ra), (b, rb)] {
            group.enter()
            DispatchQueue.global().async { let result = Result { try store.append(r, binding: authority) }; results.modify { $0.append(result) }; group.leave() }
        }
        group.wait()
        let ok = results.value.filter { if case .success = $0 { return true }; return false }
        XCTAssertEqual(ok.count, 1, "both writers committed the same base: \(results.value)")
        XCTAssertEqual(try a.load(canvasId: "canvas-a").lastSeq, 1)
        XCTAssertEqual(try b.load(canvasId: "canvas-a").lastSeq, 1)
    }

    // MARK: export and import retain everything; nothing is collected

    private func seedRichJournal(_ store: CanvasStorage, events: Int) throws -> (blobs: [String], snapshotHash: String) {
        let notices = try store.putBlob(Data("THIRD PARTY NOTICES: Puppertino MIT".utf8), binding: binding)
        var blobs = [notices], snapshotHash = ""
        for n in 1...events {
            let b = try store.putBlob(Data("checkpoint-node-\(n)".utf8), binding: binding); blobs.append(b)
            var snapshot: String?
            if n % 3 == 0 { snapshotHash = try store.putBlob(Data("snapshot-\(n)".utf8), binding: binding); snapshot = snapshotHash }
            _ = try store.append(try request("e\(n)", seq: Int64(n - 1), refs: [b] + (n == 1 ? [notices] : []), snapshot: snapshot, payload: .object([("note", .string(n == 2 ? "branch-tip" : "edit"))])), binding: binding)
        }
        return (blobs, snapshotHash)
    }
    private struct Exported { let tables: [String: CanvasJSON]; let blobs: [(String, CanvasJSON)] }
    private func parse(_ data: Data) throws -> Exported {
        guard case .object(let pairs) = try CanvasJSON.parse(data, maxBytes: 64 * 1024 * 1024) else { throw CanvasStorageError.invalid("export") }
        var tables: [String: CanvasJSON] = [:], blobs: [(String, CanvasJSON)] = []
        for (k, v) in pairs { if k == "blobs", case .object(let b) = v { blobs = b } else { tables[k] = v } }
        return Exported(tables: tables, blobs: blobs)
    }
    private func rows(_ e: Exported, _ table: String) -> [[CanvasJSON]] { (e.tables[table]?.list ?? []).map { $0.list ?? [] } }
    func testAnExportCarriesTheJournalRequestsSnapshotsEveryReferencedBlobAndNoticesAndItsRequestsReconstructTheSameBytesThroughAppend() throws {
        let url = root(), target = root(); defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: target) }
        let store = try open(url)
        let seeded = try seedRichJournal(store, events: 9)
        let exported = try parse(try store.export(canvasId: "canvas-a"))
        XCTAssertEqual(rows(exported, "events").count, 9); XCTAssertEqual(rows(exported, "requests").count, 9); XCTAssertEqual(rows(exported, "snapshots").count, 3)
        let refs = Set(rows(exported, "refs").compactMap { $0.first?.text }), blobHashes = Set(exported.blobs.map(\.0))
        XCTAssertEqual(refs, blobHashes, "every referenced blob travels with the export, and nothing else does")
        for hash in seeded.blobs + [seeded.snapshotHash] { XCTAssertTrue(blobHashes.contains(hash), "export lost \(hash)") }
        for (hash, content) in exported.blobs {
            let bytes = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(content.text))); XCTAssertEqual(CanvasBlobStore.hash(bytes), hash, "an exported blob does not hash to its address")
        }
        let notices = try XCTUnwrap(exported.blobs.first { Data(base64Encoded: $0.1.text ?? "").flatMap { String(data: $0, encoding: .utf8) }?.contains("THIRD PARTY NOTICES") == true })
        XCTAssertFalse(notices.0.isEmpty)
        // Export/request reconstruction, NOT a product importer (there is none: native archive import is deferred, see docs/CANVAS.md). The test rebuilds each append
        // request from the exported rows and puts it through the public `append` API into an empty store. Fixture limits: one event per request, synthetic snapshot bytes
        // and a synthetic notice string, no delivery descriptors, no multi-event requests and no outbox or receipt state.
        let fresh = try CanvasStorage(root: target, authority: binding, canRead: { true }, canWrite: { true })
        for (hash, content) in exported.blobs { XCTAssertEqual(try fresh.putBlob(try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(content.text))), binding: binding), hash) }
        let events = Dictionary(uniqueKeysWithValues: rows(exported, "events").map { ($0[0].integer!, try! CanvasJSON.parse(try XCTUnwrap(Data(base64Encoded: $0[1].text!)))) })
        let snapshots = Dictionary(uniqueKeysWithValues: rows(exported, "snapshots").map { ($0[0].integer!, try! CanvasJSON.parse(try XCTUnwrap(Data(base64Encoded: $0[1].text!)))) })
        for row in rows(exported, "requests").sorted(by: { $0[2].integer! < $1[2].integer! }) {
            let first = row[2].integer!, command = try CanvasJSON.parse(try XCTUnwrap(Data(base64Encoded: row[4].text!)))
            let body = try XCTUnwrap(events[first])
            let r = try CanvasAppendRequest(data: CanvasJSON.object([("canvasId", .string("canvas-a")), ("lease", try CanvasJSON.parse(JSONEncoder().encode(binding.lease))), ("requestId", .string(row[0].text!)), ("command", command), ("requestHash", .string(row[1].text!)), ("expectedSeq", .number(Double(first - 1))),
                ("events", .array([.object([("body", body)])])), ("snapshot", snapshots[first] ?? .null), ("blobRefs", .array(first == 1 ? Array(refs).sorted().map(CanvasJSON.string) : [])), ("deliveries", .array([]))]).data)
            let ack = try fresh.append(r, binding: binding)
            XCTAssertEqual(ack.firstSeq, first, "the imported request got another sequence"); XCTAssertFalse(ack.duplicate)
        }
        let again = try parse(try fresh.export(canvasId: "canvas-a"))
        // A snapshot reference is stored as `JSONEncoder` output, whose key order is not stable between encodes: compare it as JSON, the rest as bytes.
        func normalized(_ e: Exported, _ table: String) -> [[String]] {
            rows(e, table).map { row in row.enumerated().map { index, value in
                guard table == "snapshots", index == 1, let text = value.text, let data = Data(base64Encoded: text), let json = try? CanvasJSON.parse(data) else { return value.json }
                return json.hash
            } }.sorted { $0.joined() < $1.joined() }
        }
        for table in ["events", "requests", "snapshots", "refs"] { XCTAssertEqual(normalized(again, table), normalized(exported, table), "\(table) differ after import") }
        XCTAssertEqual(again.blobs.map(\.0).sorted(), exported.blobs.map(\.0).sorted())
        XCTAssertEqual(try fresh.load(canvasId: "canvas-a", fullReplay: true).events.map(\.body), try store.load(canvasId: "canvas-a", fullReplay: true).events.map(\.body), "the imported journal differs from the original")
    }
    // MARK: recovery reads the journal in bounded pages (whole-branch review I1)

    func testRecoveryPagesAreBoundedByCountAndBytesNeverEmptyBelowTheHeadAndTheHeaderCarriesNoEvents() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try open(url)
        let payload = CanvasJSON.string(String(repeating: "x", count: 100 * 1024))
        for n in 1...10 { _ = try store.append(try request("e\(n)", seq: Int64(n - 1), payload: payload), binding: binding) }
        // Bytes bound the page, count bounds it too, and the first event is always returned so a large event cannot stall paging.
        XCTAssertEqual(try store.events(canvasId: "canvas-a", after: 0, limit: 128, maxBytes: 250 * 1024).map(\.seq), [1, 2])
        XCTAssertEqual(try store.events(canvasId: "canvas-a", after: 2, limit: 3, maxBytes: 10 * 1024 * 1024).map(\.seq), [3, 4, 5])
        XCTAssertEqual(try store.events(canvasId: "canvas-a", after: 9, limit: 128).map(\.seq), [10])
        XCTAssertEqual(try store.events(canvasId: "canvas-a", after: 10, limit: 128).count, 0)
        XCTAssertEqual(try store.events(canvasId: "canvas-a", after: 0, limit: 128, maxBytes: 1).map(\.seq), [1], "a page is never empty below the head, whatever the byte bound")
        for (after, limit) in [(-1, 5), (0, 0), (0, CanvasStorage.recoveryPageEvents + 1)] { XCTAssertThrowsError(try store.events(canvasId: "canvas-a", after: Int64(after), limit: limit)) }
        // Every page together is the journal, byte for byte.
        var all: [CanvasStoredEvent] = [], after: Int64 = 0
        while case let page = try store.events(canvasId: "canvas-a", after: after, limit: 4, maxBytes: 350 * 1024), !page.isEmpty { all += page; after = page.last!.seq }
        XCTAssertEqual(all.map(\.seq), Array(1...10)); XCTAssertEqual(all.map(\.body), try store.load(canvasId: "canvas-a", fullReplay: true).events.map(\.body))
        let header = try store.load(canvasId: "canvas-a", header: true)
        XCTAssertEqual(header.lastSeq, 10); XCTAssertTrue(header.events.isEmpty)
        // Reading is a read permission: refused once it is withdrawn.
        var readable = true
        let gated = try CanvasStorage(root: url, authority: binding, canRead: { readable }, canWrite: { true }); readable = false
        XCTAssertThrowsError(try gated.events(canvasId: "canvas-a", after: 0, limit: 1))
    }
    func testTheBridgeAnswersHeaderPagesAndHeartbeatsOnlyForTheCurrentLeaseAndTellsTheWebViewItIsAlive() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try open(url)
        for n in 1...3 { _ = try store.append(try request("e\(n)", seq: Int64(n - 1)), binding: binding) }
        var live = true, loads = 0, activity = 0
        let bridge = CanvasBridge(binding: binding, storage: store, validateAuthority: { if !live { throw CanvasControlError(code: "revoked_engine", message: "revoked") } }, didLoad: { loads += 1 })
        bridge.onActivity = { activity += 1 }
        func call(_ method: String, _ payload: CanvasJSON, lease: CanvasEngineLease? = nil) throws -> CanvasJSON {
            try CanvasJSON.parse(Data(try bridge.request(CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas-a")), ("lease", try CanvasJSON.parse(JSONEncoder().encode(lease ?? binding.lease))), ("method", .string(method)), ("payload", payload)]).json).utf8))
        }
        let header = try call("load", .object([("header", .bool(true))]))
        XCTAssertEqual(header["lastSeq"]?.integer, 3); XCTAssertEqual(header["events"]?.list?.count, 0); XCTAssertEqual(loads, 1)
        XCTAssertEqual(try call("load", .null)["events"]?.list?.count, 3, "a bare load keeps the whole-bundle reply")
        let page = try call("events", .object([("after", .number(1)), ("limit", .number(5))]))
        XCTAssertEqual(page["events"]?.list?.map { $0["seq"]!.integer! }, [2, 3]); XCTAssertNotNil(page["events"]?.list?.first?["body"]?["canvasId"])
        XCTAssertEqual(try call("recoveryProgress", .number(2)).integer, 2)
        XCTAssertGreaterThanOrEqual(activity, 4, "every authorized call re-arms the recovery stall timer")
        XCTAssertThrowsError(try call("events", .object([("after", .number(0)), ("limit", .number(0))])))
        XCTAssertThrowsError(try call("events", .object([("after", .number(0))])))
        XCTAssertThrowsError(try call("recoveryProgress", .number(-1)))
        // A revoked engine is stopped between batches: its next page or heartbeat is refused.
        let before = activity
        XCTAssertThrowsError(try call("events", .object([("after", .number(0)), ("limit", .number(5))]), lease: .init(instanceId: "stale", generation: "0")))
        live = false
        for (method, payload) in [("events", CanvasJSON.object([("after", .number(0)), ("limit", .number(5))])), ("recoveryProgress", .number(1))] {
            XCTAssertThrowsError(try call(method, payload), "a revoked engine's \(method) was answered")
        }
        XCTAssertEqual(activity, before, "a refused call does not count as progress")
    }
    func testAnExportTakenWhileCommitsAreInFlightIsAConsistentPrefixAndNothingIsCollected() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = try open(url)
        let writing = DispatchGroup(); writing.enter()
        let authority = binding
        DispatchQueue.global().async {
            defer { writing.leave() }
            for n in 1...60 {
                do {
                    let blob = try store.putBlob(Data("racing-\(n)".utf8), binding: authority)
                    _ = try store.append(try self.request("r\(n)", seq: Int64(n - 1), refs: [blob]), binding: authority)
                } catch { XCTFail("writer: \(error)"); return }
            }
        }
        var exports = 0
        while writing.wait(timeout: .now() + .milliseconds(5)) == .timedOut {
            let e = try parse(try store.export(canvasId: "canvas-a")); exports += 1
            let seqs = rows(e, "events").map { $0[0].integer! }.sorted()
            XCTAssertEqual(seqs, (0..<seqs.count).map { Int64($0 + 1) }, "an in-progress export saw a gap")
            XCTAssertEqual(rows(e, "requests").count, seqs.count, "requests and events disagree mid-commit")
            XCTAssertTrue(Set(rows(e, "refs").compactMap { $0.first?.text }).isSubset(of: Set(e.blobs.map(\.0))), "an export referenced a blob it did not carry")
        }
        XCTAssertGreaterThan(exports, 0, "no export overlapped the writer")
        // Nothing collects: every blob ever stored is still there.
        let files = try FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent("blobs").path).filter { !$0.hasPrefix(".") }
        XCTAssertEqual(files.count, 60, "a blob was removed or never kept")
    }
    func testNoStoragePathDeletesOrPrunesHistory() throws {
        // No collector exists in the first release. Make that a property of the code, not of its current callers.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/FlightDeck/Canvas")
        for name in ["CanvasStorage.swift", "CanvasBlobStore.swift", "CanvasStorageEnvelope.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for forbidden in ["DELETE FROM", "DROP TABLE events", "DROP TABLE requests", "DROP TABLE snapshots", "DROP TABLE refs", "removeItem", "VACUUM"] { XCTAssertFalse(text.contains(forbidden), "\(name) contains \(forbidden)") }
        }
        let blobStore = try String(contentsOf: sources.appendingPathComponent("CanvasBlobStore.swift"), encoding: .utf8)
        XCTAssertEqual(blobStore.components(separatedBy: "unlinkat").count - 1, 1, "the only unlink is the temporary file of an in-progress put")
        XCTAssertTrue(blobStore.contains("unlinkat(directory, temporary, 0)"))
    }

    // MARK: delivery exactly once across a composed close and reopen (Task 7 carry)

    final class Receiver: CanvasDeliveryChannel {
        var availability: CanvasDeliveryDestination.Availability = .ready
        var handoffs: [(String, Data)] = []
        /// How often a drain asked where the row should go: the only proof a drain ran while the receiver was offline.
        var destinationChecks = 0
        func destination(sessionId: String) async -> CanvasDeliveryDestination { destinationChecks += 1; return .init(generation: "conversation-one", availability: availability) }
        func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome { handoffs.append((descriptor.messageId, context)); return .accepted }
    }
    final class Stub: CanvasEngineRuntime {
        let replay: () throws -> Void
        init(_ replay: @escaping () throws -> Void) { self.replay = replay }
        func boot() async throws { try replay() }
        func submit(_ command: String) async throws -> String { "{}" }
        func show() {}; func closeView() {}; func stop() {}
    }
    private func until(_ condition: @autoclosure () -> Bool, _ message: String, seconds: Double = 5) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return }; try await Task.sleep(nanoseconds: 5_000_000) }
        XCTFail(message)
    }
    private struct Queued { let id: String; let binding: CanvasStorageAuthority; let context: Data }
    /// The composed delivery path: real `CanvasControl`, real SQLite, the real `CanvasDelivery` worker and the real channel protocol, with the receiver a
    /// recording double and the engine boot stubbed (the engine's semantics are TypeScript's). The delivery timer is what hands the row off after a
    /// reopen, so this test makes the boot's own immediate drain unable to do it: the receiver is still OFFLINE when that drain runs, and only the timer
    /// can be awake when it comes back. Removing the timer re-arm in `CanvasControl.coordinator(for:)` makes it fail (see task-11-fix1-report.md).
    func testAQueuedFeedbackRowTakesExactlyOneHandoffThroughTheChannelAcrossOfflineCloseAndReopen() async throws {
        let base = root(); defer { try? FileManager.default.removeItem(at: base) }
        let me = UUID(), project = UUID(), receiver = Receiver()
        func makeControl() -> CanvasControl {
            let control = CanvasControl(root: base, resources: base, enabled: { true }, ownerProject: { $0 == me ? project : nil })
            control.deliveryChannel = receiver; control.deliveryBaseDelay = 0.01
            return control
        }
        weak var weakFirst: CanvasControl?, weakStorage: CanvasStorage?
        // 1. Queue one frozen-comment row while the receiver is offline, then close the canvas. Everything of the first controller lives only inside this
        //    function, so its references end with it.
        func queueOneRowThenClose() async throws -> Queued {
            var captured: (CanvasStorageAuthority, CanvasStorage)?
            let first = makeControl(); weakFirst = first
            first.runtimeFactory = { binding, storage, _, replay, _ in captured = (binding, storage); return Stub(replay) }
            let created = try await first.request(.init(operation: "create"), caller: .session(me), scope: .ownSession)
            let id = try XCTUnwrap(CanvasJSON.parse(Data(created.utf8))["canvasId"]?.text)
            let coordinator = try XCTUnwrap(first.coordinator(forTesting: id)); await coordinator.waitForBoot()
            XCTAssertEqual(coordinator.state, .ready)
            let (binding, storage) = try XCTUnwrap(captured), delivery = try XCTUnwrap(first.delivery(forTesting: id)); weakStorage = storage
            receiver.availability = .offline
            let context = Data(#"{"frozen":true,"threads":[]}"#.utf8), hash = try storage.putBlob(context, binding: binding)
            let grant = try await delivery.intent(.init(messageId: "message-1", destinationSessionId: binding.sessionId, action: "send-comments", contextHash: hash), binding: binding, storage: storage)
            let command = CanvasJSON.object([("messageId", .string("message-1")), ("descriptor", try CanvasJSON.parse(JSONEncoder().encode(grant.descriptor)))])
            let body = CanvasJSON.object([("schemaVersion", .number(1)), ("canvasId", .string(id)), ("documentId", .string(binding.documentId)), ("sessionId", .string(binding.sessionId)), ("eventId", .string("message-1")), ("actorId", .string("user")), ("scopeId", .string("root")), ("branchId", .string("main")), ("baseRevision", .string("r1")), ("revision", .string("r1")), ("transactionId", .string("message-1")), ("kind", .string("feedback.sent")), ("payload", .null)])
            let append = try CanvasAppendRequest(data: CanvasJSON.object([("canvasId", .string(id)), ("lease", try CanvasJSON.parse(JSONEncoder().encode(binding.lease))), ("requestId", .string("message-1")), ("command", command), ("requestHash", .string(command.hash)), ("expectedSeq", .number(0)),
                ("events", .array([.object([("body", body)])])), ("snapshot", .null), ("blobRefs", .array([])), ("deliveries", .array([try CanvasJSON.parse(JSONEncoder().encode(grant.descriptor))])), ("deliveryIntents", .array([.string(grant.intent)]))]).data)
            _ = try storage.append(append, binding: binding); delivery.authority.consume([grant.intent])
            await delivery.drain(storage: storage, binding: binding)
            XCTAssertTrue(receiver.handoffs.isEmpty, "handed off to an offline receiver")
            XCTAssertEqual(try storage.deliveryStatus("message-1", canvasId: id), "queued")
            coordinator.disable()
            try await until(!first.isDeliveryPollingArmed, "the first controller's timer never stopped", seconds: 5)
            return Queued(id: id, binding: binding, context: context)
        }
        let queued = try await queueOneRowThenClose()
        let (id, binding, context) = (queued.id, queued.binding, queued.context)
        // 2. The first controller, its coordinator, its delivery and its open storage are gone before a new controller exists.
        try await until(weakFirst == nil && weakStorage == nil, "the first controller or its open storage is still alive", seconds: 5)
        // 3. A new controller. A lease-less read comes first (the path that stranded rows before) and its timer must stop, with the receiver still offline.
        let reopened = makeControl()
        reopened.runtimeFactory = { _, _, _, replay, _ in Stub(replay) }
        _ = try await reopened.request(.init(operation: "read", canvasId: id), caller: .session(me), scope: .ownSession)
        try await until(!reopened.isDeliveryPollingArmed, "the lease-less read left delivery polling armed", seconds: 5)
        XCTAssertTrue(receiver.handoffs.isEmpty, "a lease-less read delivered")
        let startsBeforeOpen = reopened.deliveryPollingStarts, checksBeforeOpen = receiver.destinationChecks
        // 4. Open while the receiver is still offline. The boot's own immediate drain runs now, finds the destination offline and must hand nothing off;
        //    the open must also re-arm polling, which is the only thing left that can deliver once the receiver returns.
        _ = try await reopened.request(.init(operation: "open", canvasId: id), caller: .session(me), scope: .ownSession)
        let coordinator2 = try XCTUnwrap(reopened.coordinator(forTesting: id)); await coordinator2.waitForBoot()
        XCTAssertEqual(coordinator2.state, .ready)
        try await until(receiver.destinationChecks > checksBeforeOpen, "the boot's immediate drain never reached the offline receiver", seconds: 5)
        XCTAssertTrue(receiver.handoffs.isEmpty, "the immediate drain handed off to an offline receiver")
        XCTAssertGreaterThan(reopened.deliveryPollingStarts, startsBeforeOpen, "opening did not re-arm delivery polling")
        XCTAssertTrue(reopened.isDeliveryPollingArmed, "delivery polling was not armed after the open")
        // 5. Only availability changes now. No open, no boot, no read: the armed timer is the only path that can deliver.
        receiver.availability = .ready
        try await until(receiver.handoffs.count >= 1, "the queued row was never handed to the receiver by the timer after it came back")
        // Give any duplicate path time to show itself: more polls, another disable and reopen.
        try await Task.sleep(nanoseconds: 300_000_000)
        coordinator2.disable()
        _ = try await reopened.request(.init(operation: "open", canvasId: id), caller: .session(me), scope: .ownSession)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(receiver.handoffs.count, 1, "the row was handed off \(receiver.handoffs.count) times")
        XCTAssertEqual(receiver.handoffs.first?.0, "message-1"); XCTAssertEqual(receiver.handoffs.first?.1, context, "the receiver got other bytes than the frozen context")
        let statusStore = try CanvasStorage(root: base.appendingPathComponent(id), authority: binding, canRead: { true }, canWrite: { true })
        XCTAssertEqual(try statusStore.deliveryStatus("message-1", canvasId: id), "delivered")
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func modify(_ change: (inout Value) -> Void) { lock.lock(); defer { lock.unlock() }; change(&stored) }
}
