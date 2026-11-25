import XCTest
import FleetKit

final class CanvasCLITests: XCTestCase {
    func testParserSeparatesCanvasFromPeerAndDoesNotAcceptLeases() throws {
        let parsed=try CLIArguments.parse(["canvas","create","--session","self"])
        guard case .canvas(let command)=parsed.command else { return XCTFail("not canvas") }
        XCTAssertEqual(command.operation,"create"); XCTAssertEqual(command.session,"self")
        for verb in ["open","read","export","status","stream"] {
            guard case .canvas(let c)=try CLIArguments.parse(["canvas",verb,"canvas-id"]).command else { return XCTFail("not canvas") }
            XCTAssertEqual(c.canvasId,"canvas-id")
        }
        XCTAssertThrowsError(try CLIArguments.parse(["canvas","apply","id","{}","--lease","mine"]))
        XCTAssertThrowsError(try CLIArguments.parse(["canvas","stream"]))
        XCTAssertThrowsError(try CLIArguments.parse(["canvas","unknown"]))
    }
    func testExportTakesAFolderForTheArchiveAndReadTakesPagingFlags() throws {
        guard case .canvas(let export) = try CLIArguments.parse(["canvas", "export", "cid", "--out", "/tmp/archive"]).command else { return XCTFail("not canvas") }
        XCTAssertEqual(export.operation, "export"); XCTAssertEqual(export.out, "/tmp/archive")
        guard case .canvas(let bare) = try CLIArguments.parse(["canvas", "export", "cid"]).command else { return XCTFail("not canvas") }
        XCTAssertNil(bare.out)
        guard case .canvas(let read) = try CLIArguments.parse(["canvas", "read", "cid", "--after", "40", "--limit", "20"]).command else { return XCTFail("not canvas") }
        XCTAssertEqual(read.after, 40); XCTAssertEqual(read.limit, 20)
        for args in [["canvas", "export", "cid", "--out", "a", "--out", "b"], ["canvas", "read", "cid", "--after", "x"], ["canvas", "read", "cid", "--after", "-1"], ["canvas", "read", "cid", "--limit", "0"],
                     ["canvas", "read", "cid", "--out", "/tmp/x"], ["canvas", "status", "cid", "--out", "/tmp/x"], ["canvas", "export", "cid", "--after", "1"]] {
            XCTAssertThrowsError(try CLIArguments.parse(args), "\(args)")
        }
        XCTAssertTrue(CanvasArguments.help.contains("export ID --out DIR")); XCTAssertTrue(CanvasArguments.help.contains("--after SEQ"))
    }
    func testLineReaderRejectsIncompleteMalformedOversizedAndPreservesUnicode() throws {
        func reader(_ text:String)->CanvasLineReader { var data=Data(text.utf8);return CanvasLineReader{let chunk=Data(data.prefix(4096));data.removeFirst(chunk.count);return chunk} }
        XCTAssertThrowsError(try reader("{}").next())
        XCTAssertThrowsError(try reader("{bad}\n").next())
        XCTAssertThrowsError(try reader(String(repeating:"x",count:CanvasLineReader.limit+1)+"\n").next())
        let exact=#"{"é":1,"e\u0301":2}"#
        let lines=reader(exact+"\n{}\n")
        XCTAssertEqual(try lines.next(),exact);XCTAssertEqual(try lines.next(),"{}");XCTAssertNil(try lines.next())
    }
    // `stream` forwards raw bytes. Framing, UTF-8 and JSON validation live in the TS decoder,
    // so the CLI must pass a partial line or a split multi-byte sequence through untouched.
    func testChunkReaderBoundsChunksAndForwardsPartialBytesUntouched() throws {
        let original = Data(#"{"a":"é"#.utf8) + Data([0xc3]) + Data(repeating: 0x78, count: CanvasChunkReader.limit + 10)
        var input = original
        let reader = CanvasChunkReader { let chunk = Data(input.prefix(CanvasChunkReader.limit * 2)); input.removeFirst(chunk.count); return chunk }
        var received = Data()
        while true {
            let chunk = try reader.next()
            if chunk.isEmpty { break }
            XCTAssertLessThanOrEqual(chunk.count, CanvasChunkReader.limit)
            received.append(chunk)
        }
        XCTAssertEqual(received, original, "all bytes arrive in order, none validated or dropped")
    }
    struct StreamRig {
        var sent: [(id: Int, request: WireCanvasRequest)] = []
        var replies: [Int: (ServerFrame) -> Void] = [:]
        var out: [String] = [], err: [String] = [], codes: [Int32] = []
    }
    private func envelope(_ request: WireCanvasRequest) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(request.json).utf8)) as? [String: Any]) }
    private func makeRunner(chunks: [Data], rig: StreamRig, done: XCTestExpectation, reads: @escaping () -> Void = {}) -> (CanvasCommandRunner, Box) {
        let box = Box(rig)
        var queue = chunks
        let reader = CanvasChunkReader { reads(); return queue.isEmpty ? Data() : queue.removeFirst() }
        let hooks = CanvasRunnerHooks(
            send: { request in
                guard case .canvas(let wire) = request else { return -1 }
                box.rig.sent.append((box.rig.sent.count + 1, wire)); return box.rig.sent.count },
            expect: { box.rig.replies[$0] = $1 }, out: { box.rig.out.append($0) }, err: { box.rig.err.append($0) },
            finish: { box.rig.codes.append($0); done.fulfill() },
            schedule: { delay, work in if delay == 0 { DispatchQueue.main.async(execute: work) } })
        let runner = CanvasCommandRunner(command: CanvasCommand(operation: "stream", canvasId: "canvas", session: nil, json: nil), session: nil, hooks: hooks, chunks: reader, streamId: "stream-1")
        return (runner, box)
    }
    final class Box { var rig: StreamRig; init(_ rig: StreamRig) { self.rig = rig } }
    private func reply(_ lines: [String] = [], pending: Int = 0, state: String = "open", committed: Int = 0, rejected: Int = 0, refused: Int = 0, halted: Int = 0) -> ServerFrame {
        let encoded = lines.map { String(decoding: try! JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: ",")
        return .canvas(cid: 0, json: #"{"v":1,"pending":\#(pending),"state":"\#(state)","counts":{"committed":\#(committed),"rejected":\#(rejected),"refused":\#(refused),"halted":\#(halted)},"lines":[\#(encoded)]}"#)
    }
    private func pump(_ box: Box, _ n: Int, _ frame: ServerFrame) {
        guard case .canvas(_, let json) = frame else { return }
        box.rig.replies[n]?(.canvas(cid: n, json: json))
    }
    /// Ruling 2: the CLI decides nothing about a checkpoint ID. `snapshot` and `export-checkpoint` forward the ID as typed and print the control's `checkpoint_internal`
    /// refusal for a history capture, exiting nonzero; native control (CanvasIntakeOwnerTests) is what refuses, on a cache hit as on a miss.
    func testASnapshotOrExportOfAHistoryCaptureForwardsTheIDAndReportsTheControlsRefusal() throws {
        let capture = "history-" + String(repeating: "c", count: 64)
        for verb in ["snapshot", "export-checkpoint"] {
            guard case .canvas(let command) = try CLIArguments.parse(["canvas", verb, "cid", capture, "--out", "/tmp/shots"]).command else { return XCTFail("not canvas") }
            let done = expectation(description: verb), box = Box(StreamRig())
            let hooks = CanvasRunnerHooks(
                send: { request in guard case .canvas(let wire) = request else { return -1 }; box.rig.sent.append((box.rig.sent.count + 1, wire)); return box.rig.sent.count },
                expect: { box.rig.replies[$0] = $1 }, out: { box.rig.out.append($0) }, err: { box.rig.err.append($0) },
                finish: { box.rig.codes.append($0); done.fulfill() }, schedule: { _, _ in })
            CanvasCommandRunner(command: command, session: nil, hooks: hooks, chunks: CanvasChunkReader { Data() }, streamId: "s").start()
            XCTAssertEqual(box.rig.sent.count, 1); XCTAssertEqual(box.rig.sent[0].request.operation, verb); XCTAssertEqual(box.rig.sent[0].request.checkpointId, capture, "forwarded as typed")
            box.rig.replies[1]?(.err(cid: 1, code: "checkpoint_internal", message: "history captures are internal rollback bookkeeping"))
            wait(for: [done], timeout: 3)
            XCTAssertEqual(box.rig.codes, [1]); XCTAssertTrue(box.rig.err.joined().contains("checkpoint_internal"), "\(verb): the refusal is printed")
            XCTAssertEqual(box.rig.out, [])
        }
    }
    func testStreamSendsOneBase64ChunkAtATimeAndWaitsForEachReply() throws {
        let done = expectation(description: "finished")
        var reads = 0
        let (runner, box) = makeRunner(chunks: [Data("{\"id\":1}\n{\"i".utf8), Data("d\":2}\n".utf8)], rig: StreamRig(), done: done, reads: { reads += 1 })
        runner.start()
        wait(for: [expectation(description: "first").fulfilled(after: { box.rig.sent.count == 1 })], timeout: 3)
        XCTAssertEqual(reads, 1, "no read-ahead while a chunk is unacknowledged")
        let first = try envelope(box.rig.sent[0].request)
        XCTAssertEqual(box.rig.sent[0].request.operation, "stream"); XCTAssertEqual(box.rig.sent[0].request.canvasId, "canvas")
        XCTAssertEqual(first["stream"] as? String, "stream-1"); XCTAssertEqual(first["seq"] as? Int, 1)
        XCTAssertEqual(Data(base64Encoded: first["data"] as? String ?? ""), Data("{\"id\":1}\n{\"i".utf8), "bytes forwarded verbatim, even mid-record")
        pump(box, 1, reply([#"{"line":1,"status":"committed"}"#], committed: 1))
        wait(for: [expectation(description: "second").fulfilled(after: { box.rig.sent.count == 2 })], timeout: 3)
        XCTAssertEqual(try envelope(box.rig.sent[1].request)["seq"] as? Int, 2)
        pump(box, 2, reply([#"{"line":2,"status":"committed"}"#], committed: 2))
        wait(for: [expectation(description: "end").fulfilled(after: { box.rig.sent.count == 3 })], timeout: 3)
        let end = try envelope(box.rig.sent[2].request)
        XCTAssertEqual(end["end"] as? Bool, true); XCTAssertNil(end["data"])
        pump(box, 3, reply(state: "closed", committed: 2))
        wait(for: [done], timeout: 3)
        XCTAssertEqual(box.rig.codes, [0]); XCTAssertEqual(box.rig.out, [#"{"line":1,"status":"committed"}"#, #"{"line":2,"status":"committed"}"#])
    }
    func testStreamDrainsPendingRecordsBeforeReadingMoreInput() throws {
        let done = expectation(description: "finished")
        var reads = 0
        let (runner, box) = makeRunner(chunks: [Data("{}\n".utf8)], rig: StreamRig(), done: done, reads: { reads += 1 })
        runner.start()
        wait(for: [expectation(description: "first").fulfilled(after: { box.rig.sent.count == 1 })], timeout: 3)
        pump(box, 1, reply(pending: 4, committed: 8))
        wait(for: [expectation(description: "drain").fulfilled(after: { box.rig.sent.count == 2 })], timeout: 3)
        XCTAssertEqual(reads, 1, "pending records block further input (backpressure)")
        let drain = try envelope(box.rig.sent[1].request)
        XCTAssertNil(drain["data"]); XCTAssertEqual(drain["seq"] as? Int, 2)
        XCTAssertEqual(drain["drain"] as? Bool, true)
        pump(box, 2, reply(pending: 0, committed: 12))
        wait(for: [expectation(description: "end").fulfilled(after: { box.rig.sent.count == 3 && reads == 2 })], timeout: 3)
        pump(box, 3, reply(state: "closed", committed: 12))
        wait(for: [done], timeout: 3)
        XCTAssertEqual(box.rig.codes, [0])
    }
    func testStreamPrintsEveryResultAndExitsNonzeroWhenAnyRecordWasRejected() {
        let done = expectation(description: "finished")
        let (runner, box) = makeRunner(chunks: [Data("x\n".utf8)], rig: StreamRig(), done: done)
        runner.start()
        wait(for: [expectation(description: "first").fulfilled(after: { box.rig.sent.count == 1 })], timeout: 3)
        pump(box, 1, reply(["ok-1", "bad", "ok-2"], committed: 2, rejected: 1))
        wait(for: [expectation(description: "end").fulfilled(after: { box.rig.sent.count == 2 })], timeout: 3)
        pump(box, 2, reply(state: "closed", committed: 2, rejected: 1))
        wait(for: [done], timeout: 3)
        XCTAssertEqual(box.rig.out, ["ok-1", "bad", "ok-2"], "valid records on both sides of the rejection are reported")
        XCTAssertEqual(box.rig.codes, [1]); XCTAssertTrue(box.rig.err.joined().contains("2 committed, 1 rejected"))
    }
    func testStreamStopsReadingOnHaltAndOnRefusedEnvelope() {
        let halted = expectation(description: "halted")
        var reads = 0
        let (runner, box) = makeRunner(chunks: [Data("a\n".utf8), Data("b\n".utf8)], rig: StreamRig(), done: halted, reads: { reads += 1 })
        runner.start()
        wait(for: [expectation(description: "first").fulfilled(after: { box.rig.sent.count == 1 })], timeout: 3)
        pump(box, 1, reply(["stale"], state: "halted", refused: 1))
        wait(for: [halted], timeout: 3)
        XCTAssertEqual(reads, 1); XCTAssertEqual(box.rig.codes, [1]); XCTAssertEqual(box.rig.sent.count, 1)
        let refused = expectation(description: "refused")
        let (second, rig2) = makeRunner(chunks: [Data("a\n".utf8), Data("b\n".utf8)], rig: StreamRig(), done: refused)
        second.start()
        wait(for: [expectation(description: "sent").fulfilled(after: { rig2.rig.sent.count == 1 })], timeout: 3)
        rig2.rig.replies[1]?(.err(cid: 1, code: "engine_not_ready", message: "retry"))
        wait(for: [refused], timeout: 3)
        XCTAssertEqual(rig2.rig.codes, [1]); XCTAssertEqual(rig2.rig.sent.count, 1)
    }
}

private extension XCTestExpectation {
    /// Fulfils once the condition holds, polling on the main queue.
    func fulfilled(after condition: @escaping () -> Bool) -> XCTestExpectation {
        func poll() { if condition() { fulfill() } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.005, execute: poll) } }
        DispatchQueue.main.async(execute: poll); return self
    }
}

// The Task 10 tests below were declared inside `extension XCTestExpectation` (the brace above was missing), so XCTest never discovered them.
extension CanvasCLITests {
    // MARK: Task 10: comps
    func testParserTakesIntakeOwnedCreateExportCheckpointAndSnapshot() throws {
        let intake = UUID()
        guard case .canvas(let create) = try CLIArguments.parse(["canvas", "create", "--intake", intake.uuidString, "--visual", "pairing"]).command else { return XCTFail() }
        XCTAssertEqual(create.intake, intake); XCTAssertEqual(create.visual, "pairing"); XCTAssertNil(create.session)
        guard case .canvas(let export) = try CLIArguments.parse(["canvas", "export-checkpoint", "cid", "pairing-r1", "--out", "/tmp/x"]).command else { return XCTFail() }
        XCTAssertEqual(export.canvasId, "cid"); XCTAssertEqual(export.checkpointId, "pairing-r1"); XCTAssertEqual(export.out, "/tmp/x")
        XCTAssertFalse(export.player)
        guard case .canvas(let withPlayer) = try CLIArguments.parse(["canvas", "export-checkpoint", "cid", "pairing-r1", "--out", "/tmp/x", "--player"]).command else { return XCTFail() }
        XCTAssertTrue(withPlayer.player); XCTAssertEqual(withPlayer.out, "/tmp/x")
        guard case .canvas(let snap) = try CLIArguments.parse(["canvas", "snapshot", "cid", "pairing-r1", "--out", "d", "--screen", "home", "--screen", "settings", "--viewport", "phone"]).command else { return XCTFail() }
        XCTAssertEqual(snap.screens, ["home", "settings"]); XCTAssertEqual(snap.viewports, ["phone"])
        for bad in [["canvas", "create", "--intake", intake.uuidString], ["canvas", "create", "--visual", "v"], ["canvas", "create", "--intake", "nope", "--visual", "v"],
                    ["canvas", "create", "--intake", intake.uuidString, "--visual", "v", "--session", "self"], ["canvas", "export-checkpoint", "cid", "cp"], ["canvas", "export-checkpoint", "cid"],
                    ["canvas", "export-checkpoint", "cid", "cp", "--out", "a", "--out", "b"], ["canvas", "export-checkpoint", "cid", "cp", "--out", "a", "--screen", "x"],
                    ["canvas", "snapshot", "cid", "cp"], ["canvas", "status", "cid", "--out", "x"],
                    ["canvas", "snapshot", "cid", "cp", "--out", "d", "--player"], ["canvas", "export-checkpoint", "cid", "cp", "--out", "a", "--player", "--player"], ["canvas", "export", "cid", "--player"]] {
            XCTAssertThrowsError(try CLIArguments.parse(bad), bad.joined(separator: " "))
        }
    }
    func testIntakeCreateSendsTheIntakeAndNeverATab() throws {
        let intake = UUID(), t = FakeTransport(); var failure: Int32?
        let invocation = try CLIArguments.parse(["canvas", "create", "--intake", intake.uuidString, "--visual", "pairing"])
        // These two never ran (see the extension note above). The request is sent once the fleet snapshot arrives, and the runner must outlive `run()`.
        let runner = CLIRunner(invocation: invocation, transport: t, context: CLIContext(selfID: UUID(), cwd: "/w", json: true, isTTY: false), out: { _ in }, err: { _ in }, finish: { failure = $0 }, schedule: { _, _ in })
        runner.run()
        t.ready(); t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: []), reason: .initial)); withExtendedLifetime(runner) {}
        guard case .req(_, .canvas(let wire)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(wire.operation, "create"); XCTAssertEqual(wire.intake, intake); XCTAssertEqual(wire.visual, "pairing"); XCTAssertNil(wire.session, "the intake is the owner, not the caller's tab")
        XCTAssertNil(failure)
    }
    func testPlayerTravelsOnTheWireOnlyWhenAskedFor() throws {
        for (flag, expected) in [([String](), nil), (["--player"], true)] as [([String], Bool?)] {
            let t = FakeTransport()
            let runner = CLIRunner(invocation: try CLIArguments.parse(["canvas", "export-checkpoint", "cid", "cp", "--out", "/w/x"] + flag), transport: t, context: CLIContext(selfID: nil, cwd: "/w", json: true, isTTY: false), out: { _ in }, err: { _ in }, finish: { _ in }, schedule: { _, _ in })
            runner.run()
            t.ready(); t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: []), reason: .initial)); withExtendedLifetime(runner) {}
            guard case .req(_, .canvas(let wire)) = t.sent.last else { return XCTFail("\(t.sent)") }
            XCTAssertEqual(wire.player, expected, flag.joined())
        }
    }
    func testARelativeOutBecomesAbsoluteAgainstTheCallersFolder() throws {
        let t = FakeTransport()
        let invocation = try CLIArguments.parse(["canvas", "snapshot", "cid", "cp", "--out", "shots/a"])
        let runner = CLIRunner(invocation: invocation, transport: t, context: CLIContext(selfID: nil, cwd: "/Users/me/work", json: true, isTTY: false), out: { _ in }, err: { _ in }, finish: { _ in }, schedule: { _, _ in })
        runner.run()
        t.ready(); t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: []), reason: .initial)); withExtendedLifetime(runner) {}
        guard case .req(_, .canvas(let wire)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(wire.out, "/Users/me/work/shots/a"); XCTAssertEqual(wire.checkpointId, "cp"); XCTAssertNil(wire.screens)
    }
    func testWithTheAppAbsentTheCLIExitsNonZeroAndSaysToOpenFlightDeck() throws {
        for args in [["canvas", "create", "--intake", UUID().uuidString, "--visual", "v"], ["canvas", "export-checkpoint", "c", "p", "--out", "/tmp/x"], ["canvas", "snapshot", "c", "p", "--out", "/tmp/x"]] {
            let t = FakeTransport(); var code: Int32?, err: [String] = []
            CLIRunner(invocation: try CLIArguments.parse(args), transport: t, context: CLIContext(selfID: nil, cwd: "/w", json: true, isTTY: false), out: { _ in }, err: { err.append($0) }, finish: { code = $0 }, schedule: { _, _ in }).run()
            t.onDisconnect?(nil)
            XCTAssertEqual(code, 69, args.joined(separator: " ")); XCTAssertTrue(err.contains("flightdeck: open Flight Deck to make comps"), "\(err)")
        }
        // Other commands keep their old behavior: no comps hint.
        let t = FakeTransport(); var err: [String] = []
        CLIRunner(invocation: try CLIArguments.parse(["ls"]), transport: t, context: CLIContext(selfID: nil, cwd: "/w", json: true, isTTY: false), out: { _ in }, err: { err.append($0) }, finish: { _ in }, schedule: { _, _ in }).run()
        t.onDisconnect?(nil)
        XCTAssertTrue(err.isEmpty)
    }
}
