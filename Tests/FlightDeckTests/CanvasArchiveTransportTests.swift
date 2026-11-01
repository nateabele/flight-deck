import Network
import XCTest
@testable import FleetKit
@testable import FlightDeck

/// Fix round 1, whole-branch review I4. The archive a canvas exports and the journal `read` returns are both unbounded by history, while
/// the local control transport is one 4 MiB line (`FleetLineFramer`, `TimelineLimits.maximumMessageSize`). The bound stays; these prove
/// that what the CLI asks for fits it: `export --out` writes the archive to a confined file, and `read` pages. Every reply here is sent
/// through the REAL line framer at the REAL cap, over a real unix socket, as the `flightdeck` CLI receives it. Canvas is disabled.
@MainActor
final class CanvasArchiveTransportTests: XCTestCase {
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var socketPath = ""
    override func setUp() { super.setUp(); socketPath = "/tmp/fdca-\(UUID().uuidString.prefix(8)).sock" }
    override func tearDown() {
        connections.forEach { $0.cancel() }; listener?.cancel(); unlink(socketPath)
        FleetLineFramer.maximumLineLength = TimelineLimits.maximumMessageSize
        super.tearDown()
    }

    private final class Held: @unchecked Sendable { var server: NWConnection? }
    /// Sends `frame` (a Canvas reply) from a server to a client over the real framed unix socket and returns what the client received, or
    /// the error that failed the connection (EMSGSIZE for a line over the cap).
    private func deliver(_ json: String) async throws -> Result<String, Error> {
        let frame = String(decoding: try JSONEncoder().encode(ServerFrame.canvas(cid: 1, json: json)), as: UTF8.self)
        unlink(socketPath)
        let parameters = FleetSocket.lineParameters()
        parameters.requiredLocalEndpoint = .unix(path: socketPath)
        let listener = try NWListener(using: parameters); self.listener = listener
        let outcome = expectation(description: "client received or failed"); var result: Result<String, Error>?
        let held = Held()
        listener.newConnectionHandler = { server in
            held.server = server; server.start(queue: .main)
            server.send(content: Data(frame.utf8), isComplete: true, completion: .idempotent)
        }
        let ready = expectation(description: "listening"); listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .main); await fulfillment(of: [ready], timeout: 5)
        let client = NWConnection(to: .unix(path: socketPath), using: FleetSocket.lineParameters()); connections.append(client)
        client.stateUpdateHandler = { if case .failed(let error) = $0, result == nil { result = .failure(error); outcome.fulfill() } }
        client.start(queue: .main)
        client.receiveMessage { data, _, _, error in
            if let error { if result == nil { result = .failure(error); outcome.fulfill() } }
            else if let data { result = .success(String(decoding: data, as: UTF8.self)); outcome.fulfill() }
        }
        await fulfillment(of: [outcome], timeout: 20)
        listener.cancel(); client.cancel(); held.server?.cancel()
        return try XCTUnwrap(result)
    }
    /// What the CLI prints for a reply that crossed the transport.
    private func received(_ json: String) async throws -> String {
        switch try await deliver(json) {
        case .success(let line):
            guard case .canvas(_, let body) = try JSONDecoder().decode(ServerFrame.self, from: Data(line.utf8)) else { throw CanvasStorageError.invalid("not a canvas frame") }
            return body
        case .failure(let error): throw error
        }
    }

    private struct World { let service: CanvasControl; let root: URL; let canvasId: String; let store: CanvasStorage; let binding: CanvasStorageAuthority; let tab: UUID }
    private func makeWorld(events: Int, eventBytes: Int) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-archive-" + UUID().uuidString)
        let me = UUID(), project = UUID(); var enabled = true
        let service = CanvasControl(root: root, resources: root, enabled: { enabled }, ownerProject: { $0 == me ? project : nil })
        service.runtimeFactory = { _, _, _, replay, _ in StubRuntime(replay) }
        let created = try CanvasJSON.parse(Data(try await service.request(.init(operation: "create"), caller: .session(me), scope: .ownSession).utf8))
        let id = created["canvasId"]!.text!, document = created["documentId"]!.text!
        enabled = false; service.refreshEnablement()
        // The engine never runs here (Canvas is off). A second connection to the same journal plays the committed history it left.
        let binding = CanvasStorageAuthority(canvasId: id, documentId: document, sessionId: me.uuidString, lease: .init(instanceId: "engine-a", generation: "1"))
        let store = try CanvasStorage(root: root.appendingPathComponent(id), authority: binding, canRead: { true }, canWrite: { true })
        let payload = CanvasJSON.string(String(repeating: "x", count: eventBytes))
        for n in 1...events { _ = try store.append(try request(n, binding: binding, payload: payload), binding: binding) }
        return World(service: service, root: root, canvasId: id, store: store, binding: binding, tab: me)
    }
    private final class StubRuntime: CanvasEngineRuntime {
        let replay: () throws -> Void
        init(_ replay: @escaping () throws -> Void) { self.replay = replay }
        func boot() async throws { try replay() }
        func submit(_ command: String) async throws -> String { "{}" }
        func show() {}; func closeView() {}; func stop() {}
    }
    private func request(_ n: Int, binding: CanvasStorageAuthority, payload: CanvasJSON) throws -> CanvasAppendRequest {
        let id = "event-\(n)", command = CanvasJSON.object([("eventId", .string(id)), ("n", .number(Double(n)))])
        let event = CanvasJSON.object([("schemaVersion", .number(1)), ("canvasId", .string(binding.canvasId)), ("documentId", .string(binding.documentId)), ("sessionId", .string(binding.sessionId)), ("eventId", .string(id)),
            ("actorId", .string("actor")), ("scopeId", .string("root")), ("branchId", .string("main")), ("baseRevision", .string("r\(n - 1)")), ("revision", .string("r\(n)")), ("transactionId", .string(id)), ("kind", .string("mutation")), ("payload", payload)])
        return try CanvasAppendRequest(data: CanvasJSON.object([("canvasId", .string(binding.canvasId)), ("lease", try CanvasJSON.parse(JSONEncoder().encode(binding.lease))), ("requestId", .string(id)), ("command", command), ("requestHash", .string(command.hash)),
            ("expectedSeq", .number(Double(n - 1))), ("events", .array([.object([("body", event)])])), ("snapshot", .null), ("blobRefs", .array([])), ("deliveries", .array([]))]).data)
    }
    private func cleanup(_ world: World) { try? FileManager.default.removeItem(at: world.root) }

    /// 60 events of 128 KiB: the archive holds each event, its request and its command, base64: well over the 4 MiB line.
    func testAnArchiveOverTheTransportCapIsWrittenToAConfinedFileThroughOutWithCanvasDisabled() async throws {
        let world = try await makeWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(world) }
        let me = world.service
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-archive-out-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: out) }
        let reply = try await me.request(.init(operation: "export", canvasId: world.canvasId, out: out.path), caller: .human, scope: .full)
        let summary = try CanvasJSON.parse(Data(reply.utf8))
        XCTAssertLessThan(reply.utf8.count, 4096, "the reply names the file; it does not carry the archive")
        let framed = try await received(reply); XCTAssertEqual(framed, reply, "the reply crossed the real framer at the real cap")
        let file = URL(fileURLWithPath: try XCTUnwrap(summary["archive"]?.text))
        XCTAssertEqual(file.deletingLastPathComponent().resolvingSymlinksInPath().path, out.resolvingSymlinksInPath().path, "the archive landed inside --out")
        let bytes = try Data(contentsOf: file)
        XCTAssertGreaterThan(bytes.count, TimelineLimits.maximumMessageSize, "the archive is larger than one transport line, which is the point")
        XCTAssertEqual(summary["bytes"]?.integer, Int64(bytes.count)); XCTAssertEqual(summary["sha256"]?.text, CanvasBlobStore.hash(bytes))
        let archive = try CanvasJSON.parse(bytes, maxBytes: 64 * 1024 * 1024)
        XCTAssertEqual(archive["storageVersion"]?.integer, 2)
        XCTAssertEqual(archive["events"]?.list?.count, 60); XCTAssertEqual(archive["requests"]?.list?.count, 60)
        XCTAssertEqual(summary["lastSeq"]?.integer, 60)
    }
    func testAnInlineArchiveTooLargeForTheTransportIsRefusedWithAPointerToOutNotSentAndLostToTheFramer() async throws {
        let world = try await makeWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(world) }
        do {
            let reply = try await world.service.request(.init(operation: "export", canvasId: world.canvasId), caller: .human, scope: .full)
            XCTFail("a \(reply.utf8.count)-byte archive was returned as one reply")
        } catch let error as CanvasControlError { XCTAssertEqual(error.code, "export_too_large"); XCTAssertTrue(error.message.contains("--out")) }
    }
    func testReadOfALargeJournalFitsTheTransportFrame() async throws {
        let world = try await makeWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(world) }
        let reply = try await world.service.request(.init(operation: "read", canvasId: world.canvasId), caller: .human, scope: .readOnly)
        let framed = try await received(reply); XCTAssertEqual(framed, reply, "the read reply crossed the real framer at the real cap")
    }

    func testReadPagesTheJournalAndEveryPageCrossesTheFramerWithNoEventLostOrRepeated() async throws {
        let world = try await makeWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(world) }
        var after = 0, seqs: [Int64] = [], pages = 0
        while true {
            let reply = try await world.service.request(.init(operation: "read", canvasId: world.canvasId, after: after), caller: .human, scope: .readOnly)
            let framed = try await received(reply); XCTAssertEqual(framed, reply, "page \(pages) crossed the real framer at the real cap")
            let value = try CanvasJSON.parse(Data(reply.utf8))
            XCTAssertEqual(value["recovery"]?["lastSeq"]?.integer, 60)
            seqs += (value["recovery"]?["events"]?.list ?? []).map { $0["seq"]!.integer! }
            pages += 1
            guard let next = value["page"]?["nextAfter"]?.integer else { break }
            XCTAssertGreaterThan(next, Int64(after)); after = Int(next)
        }
        XCTAssertEqual(seqs, Array(1...60), "every event exactly once, in order")
        XCTAssertGreaterThan(pages, 3, "128 KiB events are not carried 60 to a reply")
        // A small limit is honoured, and a page past the head is empty with nothing more to read.
        let two = try CanvasJSON.parse(Data(try await world.service.request(.init(operation: "read", canvasId: world.canvasId, after: 10, limit: 2), caller: .human, scope: .readOnly).utf8))
        XCTAssertEqual((two["recovery"]?["events"]?.list ?? []).map { $0["seq"]!.integer! }, [11, 12]); XCTAssertEqual(two["page"]?["nextAfter"]?.integer, 12)
        let past = try CanvasJSON.parse(Data(try await world.service.request(.init(operation: "read", canvasId: world.canvasId, after: 60), caller: .human, scope: .readOnly).utf8))
        XCTAssertEqual(past["recovery"]?["events"]?.list?.count, 0); XCTAssertTrue(past["page"]?["nextAfter"].map { if case .null = $0 { return true }; return false } ?? false)
    }
    func testASmallJournalStillReadsInOneReplyAsBefore() async throws {
        let world = try await makeWorld(events: 5, eventBytes: 100); defer { cleanup(world) }
        let value = try CanvasJSON.parse(Data(try await world.service.request(.init(operation: "read", canvasId: world.canvasId), caller: .human, scope: .readOnly).utf8))
        XCTAssertEqual(value["recovery"]?["events"]?.list?.count, 5)
        XCTAssertTrue(value["page"]?["nextAfter"].map { if case .null = $0 { return true }; return false } ?? false)
        let inline = try await world.service.request(.init(operation: "export", canvasId: world.canvasId), caller: .human, scope: .readOnly)
        XCTAssertEqual(try CanvasJSON.parse(Data(inline.utf8))["storageVersion"]?.integer, 2, "a small archive is still returned inline")
    }
    func testWritingAnArchiveNeedsMoreThanReadOnlyScopeAndStaysInsideTheFolderItWasGiven() async throws {
        let world = try await makeWorld(events: 3, eventBytes: 100); defer { cleanup(world) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-archive-out-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: out) }
        // The owning tab's agent at a read-only scope may read and export inline, but a folder write is a write.
        do { _ = try await world.service.request(.init(operation: "export", canvasId: world.canvasId, out: out.path), caller: .session(world.tab), scope: .readOnly); XCTFail("a read-only scope wrote to the disk") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "out_of_scope") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        do { _ = try await world.service.request(.init(operation: "export", canvasId: world.canvasId, out: "relative/dir"), caller: .human, scope: .full); XCTFail("a relative folder was accepted") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "out_unavailable") }
        // Someone else's file in the folder: nothing is written and nothing of theirs is touched.
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: out.appendingPathComponent("notes.txt"))
        do { _ = try await world.service.request(.init(operation: "export", canvasId: world.canvasId, out: out.path), caller: .human, scope: .full); XCTFail("wrote into a folder holding other files") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "out_unavailable") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), ["notes.txt"])
        try FileManager.default.removeItem(at: out.appendingPathComponent("notes.txt"))
        // A link in place of the folder is not followed.
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-archive-link-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: out)
        do { _ = try await world.service.request(.init(operation: "export", canvasId: world.canvasId, out: link.path), caller: .human, scope: .full); XCTFail("followed a symbolic link") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "out_unavailable") }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        // The same canvas exported twice replaces its own archive, and a partial file never survives.
        for _ in 0..<2 { _ = try await world.service.request(.init(operation: "export", canvasId: world.canvasId, out: out.path), caller: .human, scope: .full) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [CanvasArchiveWriter.fileName(canvasId: world.canvasId)])
    }
    func testStreamingTheArchiveIsTheSameBytesAsTheInlineExportForTheSameJournal() async throws {
        let world = try await makeWorld(events: 7, eventBytes: 300); defer { cleanup(world) }
        _ = try world.store.putBlob(Data("pinned bytes".utf8), binding: world.binding)
        let inline = try CanvasJSON.parse(try world.store.export(canvasId: world.canvasId), maxBytes: 64 * 1024 * 1024)
        var streamed = Data(); let info = try world.store.exportArchive(canvasId: world.canvasId) { streamed.append($0) }
        let archive = try CanvasJSON.parse(streamed, maxBytes: 64 * 1024 * 1024)
        for table in ["storageVersion", "identity", "events", "requests", "snapshots", "refs", "outbox", "receipts", "blobs"] { XCTAssertEqual(archive[table]?.json, inline[table]?.json, "\(table) differs") }
        XCTAssertEqual(streamed, try world.store.export(canvasId: world.canvasId), "the streamed archive is the inline export, byte for byte")
        XCTAssertEqual(info.lastSeq, 7); XCTAssertEqual(info.events, 7)
    }
}
