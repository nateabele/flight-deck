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
    /// `information` is what a live engine reports about itself (a saved query reply); a canvas that has some keeps its engine on.
    private func makeWorld(events: Int, eventBytes: Int, information: String? = nil) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-archive-" + UUID().uuidString)
        let me = UUID(), project = UUID(); var enabled = true
        let service = CanvasControl(root: root, resources: root, enabled: { enabled }, ownerProject: { $0 == me ? project : nil })
        service.runtimeFactory = { _, _, _, replay, _ in StubRuntime(replay, information: information) }
        let created = try CanvasJSON.parse(Data(try await service.request(.init(operation: "create"), caller: .session(me), scope: .ownSession).utf8))
        let id = created["canvasId"]!.text!, document = created["documentId"]!.text!
        if information == nil { enabled = false; service.refreshEnablement() }
        // The engine never runs here (Canvas is off). A second connection to the same journal plays the committed history it left.
        let binding = CanvasStorageAuthority(canvasId: id, documentId: document, sessionId: me.uuidString, lease: .init(instanceId: "engine-a", generation: "1"))
        let store = try CanvasStorage(root: root.appendingPathComponent(id), authority: binding, canRead: { true }, canWrite: { true })
        let payload = CanvasJSON.string(String(repeating: "x", count: eventBytes))
        for n in stride(from: 1, through: events, by: 1) { _ = try store.append(try request(n, binding: binding, payload: payload), binding: binding) }
        return World(service: service, root: root, canvasId: id, store: store, binding: binding, tab: me)
    }
    private final class StubRuntime: CanvasEngineRuntime {
        let replay: () throws -> Void
        let information: String?
        init(_ replay: @escaping () throws -> Void, information: String? = nil) { self.replay = replay; self.information = information }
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
    /// Appends one event per payload after the `world`'s `already` committed events.
    private func append(_ payloads: [CanvasJSON], to world: World, already: Int = 0) throws {
        for (offset, payload) in payloads.enumerated() { _ = try world.store.append(try request(already + offset + 1, binding: world.binding, payload: payload), binding: world.binding) }
    }
    /// A string whose every character is a quote or a backslash: JSON escapes it once in the event body and again as the reply's `canvasJSON` String.
    private func escapeHeavy(_ characters: Int) -> CanvasJSON { .string(String((0..<characters).map { $0 % 2 == 0 ? "\"" : "\\" })) }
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

    /// Fix round 2, whole-branch fix review F2. A body of ~2.6 MB is under the raw event limit, but quote and backslash characters escape a second
    /// time inside the reply's `canvasJSON` String, so the frame would be ~5.2 MB: over the 4 MiB cap, and the CLI's connection would die.
    func testAReadWhoseFirstEventIsHeavyWithQuotesAndBackslashesNeverBecomesAnOversizedFrame() async throws {
        let world = try await makeWorld(events: 0, eventBytes: 0); defer { cleanup(world) }
        try append([escapeHeavy(1_300_000)], to: world)
        let stored = try world.store.events(canvasId: world.canvasId, after: 0, limit: 1)
        XCTAssertLessThan(stored[0].body.count, CanvasControl.readEventLimit, "the premise: the raw event is under the raw limit")
        XCTAssertGreaterThan(stored[0].body.count, CanvasControl.readPageBytes, "and larger than an ordinary page")
        do {
            let reply = try await world.service.request(.init(operation: "read", canvasId: world.canvasId), caller: .human, scope: .readOnly)
            let framed = try await received(reply)   // before the fix this throws EMSGSIZE at the real framer
            XCTFail("a \(reply.utf8.count)-byte reply, \(framed.utf8.count) bytes after the frame, was returned for a page that cannot fit")
        } catch let error as CanvasControlError {
            XCTAssertEqual(error.code, "read_event_too_large"); XCTAssertTrue(error.message.contains("--out")); XCTAssertTrue(error.message.contains("Event 1 "))
            XCTAssertLessThan(error.message.utf8.count, 1024, "the refusal is small")
        }
    }
    /// A page that is too large only because of its escaping is trimmed to fewer events, and the next page continues with no event lost or repeated.
    func testAPageIsTrimmedUntilItsEncodedFrameFitsAndPagingStillVisitsEveryEventOnce() async throws {
        let world = try await makeWorld(events: 0, eventBytes: 0); defer { cleanup(world) }
        try append(Array(repeating: escapeHeavy(280_000), count: 8), to: world)   // ~560 KB each raw (two to a raw page), ~1.1 MB each in the frame
        let original = CanvasControl.readWireLimit; defer { CanvasControl.readWireLimit = original }
        CanvasControl.readWireLimit = 1_500_000   // one fits, two do not
        var after = 0, seqs: [Int64] = [], pages = 0
        while true {
            let reply = try await world.service.request(.init(operation: "read", canvasId: world.canvasId, after: after), caller: .human, scope: .readOnly)
            let framed = try await received(reply); XCTAssertEqual(framed, reply)
            let value = try CanvasJSON.parse(Data(reply.utf8))
            let page = (value["recovery"]?["events"]?.list ?? []).map { $0["seq"]!.integer! }
            XCTAssertLessThanOrEqual(page.count, 1, "page \(pages) fits the encoded budget"); seqs += page; pages += 1
            guard let next = value["page"]?["nextAfter"]?.integer else { break }
            XCTAssertEqual(next, page.last, "the cursor is the last event the page carried"); after = Int(next)
        }
        XCTAssertEqual(seqs, Array(1...8)); XCTAssertEqual(pages, 8)
    }

    /// Fix round 2, F3. `--out` is checked, and then the archive is opened for writing: a swap between those two moments must not redirect it.
    private func swapSeam(_ out: URL, with elsewhere: URL) -> () -> Void {
        let moved = out.deletingLastPathComponent().appendingPathComponent(out.lastPathComponent + ".moved")
        return {
            try? FileManager.default.moveItem(at: out, to: moved)
            try? FileManager.default.createSymbolicLink(at: out, withDestinationURL: elsewhere)
        }
    }
    private func tempFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-race-\(name)-" + UUID().uuidString); try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    func testAnOutFolderReplacedByASymbolicLinkAfterTheCheckDoesNotRedirectTheArchive() async throws {
        let world = try await makeWorld(events: 3, eventBytes: 100); defer { cleanup(world) }
        let parent = try tempFolder("leaf"), elsewhere = try tempFolder("elsewhere"); defer { try? FileManager.default.removeItem(at: parent); try? FileManager.default.removeItem(at: elsewhere) }
        let out = parent.appendingPathComponent("out")
        XCTAssertThrowsError(try CanvasArchiveWriter.write(store: world.store, canvasId: world.canvasId, out: out.path, beforeOpen: swapSeam(out, with: elsewhere))) { error in
            XCTAssertEqual((error as? CanvasControlError)?.code, "out_unavailable")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [], "nothing was written where the link points")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.appendingPathComponent("out.moved").path), [], "and nothing in the folder that moved: no archive, no partial file")
    }
    func testAnAncestorOfOutReplacedByASymbolicLinkAfterTheCheckDoesNotRedirectTheArchive() async throws {
        let world = try await makeWorld(events: 3, eventBytes: 100); defer { cleanup(world) }
        let root = try tempFolder("ancestor"), elsewhere = try tempFolder("elsewhere"); defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: elsewhere) }
        let ancestor = root.appendingPathComponent("a"), out = ancestor.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // The link target has a folder with the same relative name, so a followed path finds a perfectly ordinary directory.
        try FileManager.default.createDirectory(at: elsewhere.appendingPathComponent("out"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try CanvasArchiveWriter.write(store: world.store, canvasId: world.canvasId, out: out.path, beforeOpen: swapSeam(ancestor, with: elsewhere))) { error in
            XCTAssertEqual((error as? CanvasControlError)?.code, "out_unavailable")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.appendingPathComponent("out").path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("a.moved/out").path), [])
    }
    func testAnEarlierArchiveSurvivesAnExportThatIsRefusedByTheRace() async throws {
        let world = try await makeWorld(events: 3, eventBytes: 100); defer { cleanup(world) }
        let parent = try tempFolder("keep"), elsewhere = try tempFolder("elsewhere"); defer { try? FileManager.default.removeItem(at: parent); try? FileManager.default.removeItem(at: elsewhere) }
        let out = parent.appendingPathComponent("out"), name = CanvasArchiveWriter.fileName(canvasId: world.canvasId)
        _ = try CanvasArchiveWriter.write(store: world.store, canvasId: world.canvasId, out: out.path)
        let first = try Data(contentsOf: out.appendingPathComponent(name))
        XCTAssertThrowsError(try CanvasArchiveWriter.write(store: world.store, canvasId: world.canvasId, out: out.path, beforeOpen: swapSeam(out, with: elsewhere)))
        XCTAssertEqual(try Data(contentsOf: parent.appendingPathComponent("out.moved").appendingPathComponent(name)), first, "the earlier archive is exactly as it was")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.appendingPathComponent("out.moved").path), [name], "no partial file remains beside it")
    }

    // MARK: the real `flightdeck` process (fix round 2, E1)
    //
    // The tests above send a reply through the real framer; these run the actual `flightdeck` CLI binary built from this candidate. What is real: the
    // binary's argv and environment, its connect to a real unix control socket, its `hello` carrying a real minted caller token, the real
    // `FleetService` (token verification, scope policy, request dispatch) in front of the real `CanvasControl`, the real framer in both directions,
    // the binary's stdout, stderr and exit status. What is substituted: the engine runtime (Canvas is DISABLED, so none runs and none is needed), the
    // committed journal (events appended through the real storage by a second connection, as the engine would have), and the rest of the app
    // (no windows, sessions or providers; the service has one registered tab, which is the token's owner).
    private struct CLIWorld { let world: World; let fleet: FleetService; let socket: URL; let token: String; let binary: URL }
    private func cliBinary() throws -> URL {
        // The unit bundle sits in the built app's PlugIns, and the app embeds the CLI beside its own executable (never launched here: only `flightdeck` runs).
        let plugIns = Bundle(for: CanvasArchiveTransportTests.self).bundleURL.deletingLastPathComponent()
        let candidates = [plugIns.deletingLastPathComponent().appendingPathComponent("MacOS/flightdeck")]
        guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { throw CanvasStorageError.invalid("no built flightdeck binary beside the test bundle: \(candidates.map(\.path))") }
        return found
    }
    private func makeCLIWorld(events: Int = 0, eventBytes: Int = 0, information: String? = nil) async throws -> CLIWorld {
        let world = try await makeWorld(events: events, eventBytes: eventBytes, information: information)
        let secret = Data(repeating: 7, count: 32)
        let fleet = FleetService(store: SessionStore(provider: nil, persistence: nil), preferences: PreferencesStore(persistence: nil), armer: PairingArmer(), controlSecret: secret)
        fleet.canvas = world.service; fleet.scopeLevel = { .ownSession }
        let directory = URL(fileURLWithPath: "/tmp/fdcli-\(UUID().uuidString.prefix(8))"); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { fleet.stop(); try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("control.sock"); try await fleet.startLocal(at: socket)
        return CLIWorld(world: world, fleet: fleet, socket: socket, token: ControlEnvironment.token(for: world.tab, secret: secret), binary: try cliBinary())
    }
    private struct CLIResult { let status: Int32; let stdout: String; let stderr: String }
    /// Runs the real binary and waits without blocking the main actor, which the in-process service needs to answer it.
    private func flightdeck(_ cli: CLIWorld, _ arguments: [String]) async throws -> CLIResult {
        let process = Process(); process.executableURL = cli.binary; process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "FLIGHT_DECK_CONTROL_SOCKET": cli.socket.path, "FLIGHT_DECK_CALLER": cli.token, "FLIGHT_DECK_SESSION_ID": cli.world.tab.uuidString]
        let out = Pipe(), err = Pipe(); process.standardOutput = out; process.standardError = err; process.standardInput = FileHandle.nullDevice
        final class Collected: @unchecked Sendable { let lock = NSLock(); var out = Data(), err = Data() }
        let collected = Collected()
        out.fileHandleForReading.readabilityHandler = { handle in let data = handle.availableData; collected.lock.lock(); collected.out.append(data); collected.lock.unlock() }
        err.fileHandleForReading.readabilityHandler = { handle in let data = handle.availableData; collected.lock.lock(); collected.err.append(data); collected.lock.unlock() }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        out.fileHandleForReading.readabilityHandler = nil; err.fileHandleForReading.readabilityHandler = nil
        collected.lock.lock(); defer { collected.lock.unlock() }
        let rest = (try? out.fileHandleForReading.readToEnd()) ?? Data(), restErr = (try? err.fileHandleForReading.readToEnd()) ?? Data()
        return CLIResult(status: status, stdout: String(decoding: collected.out + rest, as: UTF8.self), stderr: String(decoding: collected.err + restErr, as: UTF8.self))
    }

    func testTheRealCLIWritesAnArchiveOverFourMiBThroughOutWithCanvasDisabledAndTheFileIsTheJournal() async throws {
        let cli = try await makeCLIWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(cli.world) }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-cli-out-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: out) }
        let result = try await flightdeck(cli, ["canvas", "export", cli.world.canvasId, "--out", out.path])
        XCTAssertEqual(result.status, 0, "stderr: \(result.stderr)")
        XCTAssertEqual(result.stderr, "")
        let summary = try CanvasJSON.parse(Data(result.stdout.utf8))
        let file = URL(fileURLWithPath: try XCTUnwrap(summary["archive"]?.text)), bytes = try Data(contentsOf: file)
        XCTAssertEqual(file.deletingLastPathComponent().resolvingSymlinksInPath().path, out.resolvingSymlinksInPath().path)
        XCTAssertGreaterThan(bytes.count, TimelineLimits.maximumMessageSize, "the archive is larger than one transport line")
        XCTAssertEqual(summary["bytes"]?.integer, Int64(bytes.count)); XCTAssertEqual(summary["sha256"]?.text, CanvasBlobStore.hash(bytes), "the file's hash is the one the CLI printed")
        let archive = try CanvasJSON.parse(bytes, maxBytes: 64 * 1024 * 1024)
        XCTAssertEqual(summary["lastSeq"]?.integer, 60, "the head"); XCTAssertEqual(archive["events"]?.list?.count, 60)
        XCTAssertEqual(try cli.world.store.export(canvasId: cli.world.canvasId), bytes, "the CLI's file is the archive the storage exports, byte for byte")
    }
    func testTheRealCLIPagesTheJournalAndEverySequenceAppearsExactlyOnceThroughTheUnchangedFramer() async throws {
        let cli = try await makeCLIWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(cli.world) }
        XCTAssertEqual(FleetLineFramer.maximumLineLength, TimelineLimits.maximumMessageSize, "the framer is the production one at its production cap")
        var after = 0, seqs: [Int64] = [], pages = 0
        while true {
            let result = try await flightdeck(cli, ["canvas", "read", cli.world.canvasId, "--after", String(after), "--limit", "128"])
            XCTAssertEqual(result.status, 0, "page \(pages) stderr: \(result.stderr)")
            let value = try CanvasJSON.parse(Data(result.stdout.utf8))
            XCTAssertLessThanOrEqual(result.stdout.utf8.count, TimelineLimits.maximumMessageSize)
            seqs += (value["recovery"]?["events"]?.list ?? []).map { $0["seq"]!.integer! }
            pages += 1
            guard let next = value["page"]?["nextAfter"]?.integer else { break }
            XCTAssertGreaterThan(next, Int64(after)); after = Int(next)
        }
        XCTAssertEqual(seqs, Array(1...60), "every event exactly once, in order"); XCTAssertGreaterThan(pages, 3)
    }
    func testTheRealCLIRefusesAnInlineExportThatCannotFitWithANonzeroExitAndThePointerToOut() async throws {
        let cli = try await makeCLIWorld(events: 60, eventBytes: 128 * 1024); defer { cleanup(cli.world) }
        let result = try await flightdeck(cli, ["canvas", "export", cli.world.canvasId])
        XCTAssertNotEqual(result.status, 0); XCTAssertEqual(result.stdout, "", "no archive was returned")
        XCTAssertTrue(result.stderr.contains("export_too_large"), result.stderr); XCTAssertTrue(result.stderr.contains("--out"), result.stderr)
    }
    func testTheRealCLIReadingAHeavilyEscapedFirstEventGetsTheSmallRefusalNotADeadConnection() async throws {
        let cli = try await makeCLIWorld(); defer { cleanup(cli.world) }
        try append([escapeHeavy(1_300_000)], to: cli.world)
        let result = try await flightdeck(cli, ["canvas", "read", cli.world.canvasId])
        XCTAssertNotEqual(result.status, 0); XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("read_event_too_large"), result.stderr); XCTAssertTrue(result.stderr.contains("--out"), result.stderr)
        XCTAssertFalse(result.stderr.contains("cannot reach"), "the connection was not lost to the framer: \(result.stderr)")
    }

    // MARK: read metadata that is large on its own (fix round 3, R2)

    /// A valid reply of a saved query, as `history.preview` returns one: far over the whole transport line by itself, under native JSON's parse limit.
    private func largeInformation(_ bytes: Int = 5 * 1024 * 1024) -> String { CanvasJSON.object([("preview", .string(String(repeating: "p", count: bytes)))]).json }
    private func page(_ world: World, after: Int? = nil) async throws -> (reply: String, value: CanvasJSON) {
        let reply = try await world.service.request(.init(operation: "read", canvasId: world.canvasId, after: after), caller: .human, scope: .readOnly)
        let framed = try await received(reply); XCTAssertEqual(framed, reply, "the reply crosses the real framer whole")
        return (reply, try CanvasJSON.parse(Data(reply.utf8)))
    }
    func testAReadAtTheHeadWithLargeEngineInformationReturnsAnEmptyPageNotACrash() async throws {
        let world = try await makeWorld(events: 3, eventBytes: 100, information: largeInformation()); defer { cleanup(world) }
        for after in [3, 50] {
            let (_, value) = try await page(world, after: after)
            XCTAssertEqual(value["recovery"]?["events"]?.list?.count, 0); XCTAssertEqual(value["page"]?["returned"]?.integer, 0)
            XCTAssertEqual(value["recovery"]?["lastSeq"]?.integer, 3)
        }
    }
    func testAReadWithOneSmallEventAndLargeEngineInformationReturnsThatEvent() async throws {
        let world = try await makeWorld(events: 1, eventBytes: 100, information: largeInformation()); defer { cleanup(world) }
        let (reply, value) = try await page(world)
        XCTAssertEqual((value["recovery"]?["events"]?.list ?? []).map { $0["seq"]!.integer! }, [1])
        XCTAssertLessThan(reply.utf8.count, 256 * 1024, "the oversized information was bounded on its own, not carried")
    }
    func testAReadOfSeveralEventsWithLargeEngineInformationStillPagesEveryEventOnce() async throws {
        let world = try await makeWorld(events: 5, eventBytes: 100, information: largeInformation()); defer { cleanup(world) }
        let (_, value) = try await page(world)
        XCTAssertEqual((value["recovery"]?["events"]?.list ?? []).map { $0["seq"]!.integer! }, [1, 2, 3, 4, 5])
    }
    func testAnOrdinaryEmptyReadAndSmallInformationAreUnchanged() async throws {
        let small = CanvasJSON.object([("preview", .string("small"))]).json
        let world = try await makeWorld(events: 2, eventBytes: 100, information: small); defer { cleanup(world) }
        let (_, value) = try await page(world, after: 2)
        XCTAssertEqual(value["recovery"]?["events"]?.list?.count, 0)
        XCTAssertEqual(value["registration"]?["engine"]?["preview"]?.text, "small", "information that fits is carried as it was")
        let empty = try await makeWorld(events: 0, eventBytes: 0); defer { cleanup(empty) }
        let (_, none) = try await page(empty)
        XCTAssertEqual(none["recovery"]?["events"]?.list?.count, 0)
    }
    func testTheRealCLIReadsAtTheHeadOfACanvasWhoseEngineInformationIsLarge() async throws {
        let cli = try await makeCLIWorld(events: 3, eventBytes: 100, information: largeInformation()); defer { cleanup(cli.world) }
        let result = try await flightdeck(cli, ["canvas", "read", cli.world.canvasId, "--after", "3"])
        XCTAssertEqual(result.status, 0, "stderr: \(result.stderr)")
        let value = try CanvasJSON.parse(Data(result.stdout.utf8))
        XCTAssertEqual(value["page"]?["returned"]?.integer, 0); XCTAssertEqual(value["recovery"]?["lastSeq"]?.integer, 3)
        let first = try await flightdeck(cli, ["canvas", "read", cli.world.canvasId])
        XCTAssertEqual(first.status, 0, "stderr: \(first.stderr)")
        XCTAssertEqual(try CanvasJSON.parse(Data(first.stdout.utf8))["page"]?["returned"]?.integer, 3)
    }
}
