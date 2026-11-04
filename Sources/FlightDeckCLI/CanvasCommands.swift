import Foundation
import FleetKit

public struct CanvasCommand: Equatable {
    public let operation: String
    public let canvasId: String?
    public var session: String?
    public let json: String?
    /// `create --intake UUID --visual ID`.
    public var intake: UUID?
    public var visual: String?
    /// `export-checkpoint` and `snapshot`: the checkpoint, the output folder as typed, and (snapshot) what to capture.
    public var checkpointId: String?
    public var out: String?
    public var screens: [String] = []
    public var viewports: [String] = []
    /// `read`: where the page starts (after this sequence) and how many events at most. `export`: `out` is the archive folder.
    public var after: Int?
    public var limit: Int?
    /// `export-checkpoint --player`.
    public var player = false
    public init(operation: String, canvasId: String?, session: String?, json: String?, intake: UUID? = nil, visual: String? = nil,
                checkpointId: String? = nil, out: String? = nil, screens: [String] = [], viewports: [String] = [], after: Int? = nil, limit: Int? = nil) {
        self.operation = operation; self.canvasId = canvasId; self.session = session; self.json = json; self.intake = intake; self.visual = visual
        self.checkpointId = checkpointId; self.out = out; self.screens = screens; self.viewports = viewports; self.after = after; self.limit = limit
    }
}
enum CanvasArguments {
    /// What the CLI says when the app is not running: a comp is made by the app's canvas engine, so there is nothing to wait for.
    public static let appAbsent = "open Flight Deck to make comps"
    static let help = """
    flightdeck canvas — persistent app-owned previews (enable in Settings → Devices)

      create [--session self|ID]   register a canvas; boot without opening a window
      create --intake UUID --visual ID
                                  the canvas an intake owns for one visual (the same one every time)
      export-checkpoint ID CHECKPOINT --out DIR [--player]
                                  static pages, assets/ and checkpoint.json of one retained checkpoint;
                                  --player adds player.html, player.js and document.json (clickable flows)
      snapshot ID CHECKPOINT --out DIR [--screen ID]... [--viewport ID]...
                                  snapshot@SCREEN-VIEWPORT.png per page (default: every screen at the default
                                  viewport, plus the default screen at every viewport)
      open ID                     show the existing canvas window
      status ID                   lifecycle, validated engine revision and sequence
      read ID [--after SEQ] [--limit N]
                                  registration and the committed journal, one bounded page at a time (works disabled).
                                  The reply names page.nextAfter while more remain: pass it as --after for the next page
      export ID                   self-contained durable archive in the reply, when it is small enough (works disabled)
      export ID --out DIR         the same archive written to DIR/canvas-ID.archive.json, however large (works disabled)
      apply ID JSON|-             apply one complete TS command; stdin requires newline
      stream ID                   NDJSON on stdin; one result line per record, each committed before the next

    stream sends raw bytes in bounded chunks and waits for each reply. A record counts only
    once its newline arrives; a malformed record is reported and the records around it still
    apply. Exit status is 1 if any record was rejected, refused or halted the stream.

    Use status after create. engine_not_ready means no mutation was queued: retry the
    same event ID after ready. The initial document has root node "root" and branch "main";
    use engine.revision from status as baseRevision. Keep event IDs stable across retries.
    """
    static func number(_ text: String, _ flag: String, minimum: Int) throws -> Int {
        guard let value = Int(text), value >= minimum else { throw CLIUsageError("canvas read: \(flag) needs a whole number of at least \(minimum)") }
        return value
    }
    static func parse(_ cursor: inout CLIArguments.Cursor) throws -> CanvasCommand {
        guard let op = cursor.optionalPositional() else {
            if let flag = cursor.nextFlag(), flag != "--help" && flag != "-h" { throw CLIUsageError("canvas: unknown flag \(flag)") }
            return CanvasCommand(operation: "help", canvasId: nil, session: nil, json: nil)
        }
        guard ["create", "open", "read", "export", "status", "apply", "stream", "export-checkpoint", "snapshot"].contains(op) else { throw CLIUsageError("canvas: unknown operation \(op)") }
        let id = op == "create" ? nil : try cursor.requirePositional("canvas \(op) requires a canvas ID")
        let writes = op == "export-checkpoint" || op == "snapshot"
        let checkpoint = writes ? try cursor.requirePositional("canvas \(op) requires a checkpoint ID") : nil
        let json = op == "apply" ? try cursor.requirePositional("canvas apply requires JSON or - for stdin") : nil
        var command = CanvasCommand(operation: op, canvasId: id, session: nil, json: json, checkpointId: checkpoint)
        while let flag = cursor.nextFlag() {
            switch (op, flag) {
            case ("create", "--session") where command.session == nil && command.intake == nil: command.session = try cursor.require(after: flag)
            case ("create", "--intake") where command.intake == nil && command.session == nil:
                guard let uuid = UUID(uuidString: try cursor.require(after: flag)) else { throw CLIUsageError("canvas create: --intake needs an intake UUID") }
                command.intake = uuid
            case ("create", "--visual") where command.visual == nil: command.visual = try cursor.require(after: flag)
            case ("export-checkpoint", "--out"), ("snapshot", "--out"): guard command.out == nil else { throw CLIUsageError("canvas \(op): --out given twice") }; command.out = try cursor.require(after: flag)
            case ("export-checkpoint", "--player") where !command.player: command.player = true
            case ("export", "--out"): guard command.out == nil else { throw CLIUsageError("canvas export: --out given twice") }; command.out = try cursor.require(after: flag)
            case ("read", "--after") where command.after == nil: command.after = try Self.number(try cursor.require(after: flag), flag, minimum: 0)
            case ("read", "--limit") where command.limit == nil: command.limit = try Self.number(try cursor.require(after: flag), flag, minimum: 1)
            case ("snapshot", "--screen"): command.screens.append(try cursor.require(after: flag))
            case ("snapshot", "--viewport"): command.viewports.append(try cursor.require(after: flag))
            default: throw CLIUsageError("canvas \(op): unexpected flag \(flag)")
            }
        }
        if op == "create", (command.intake == nil) != (command.visual == nil) { throw CLIUsageError("canvas create: --intake and --visual go together") }
        if writes, command.out == nil { throw CLIUsageError("canvas \(op) requires --out DIR") }
        return command
    }
}

// Only complete bounded lines leave this reader. EOF with a partial command is a refusal,
// not permission to apply the prefix. The producer waits for each durable ack before reading more.
final class CanvasLineReader {
    static let limit = 1024 * 1024
    private var buffer = Data()
    private let read: () throws -> Data
    init(read: @escaping () throws -> Data = { try FileHandle.standardInput.read(upToCount: 4096) ?? Data() }) { self.read = read }
    func next() throws -> String? {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]; buffer.removeSubrange(...end)
                guard line.count <= Self.limit, let text = String(data: line, encoding: .utf8), !text.isEmpty else { throw CLIUsageError("canvas: invalid/oversized JSON line") }
                _ = try JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed])
                return text
            }
            guard buffer.count <= Self.limit else { throw CLIUsageError("canvas: JSON line exceeds 1 MiB") }
            let chunk = try read()
            guard !chunk.isEmpty else {
                guard buffer.isEmpty else { throw CLIUsageError("canvas: incomplete JSON line (newline required)") }
                return nil
            }
            guard chunk.count <= 4096 else { throw CLIUsageError("canvas: input chunk exceeds 4096 bytes") }
            buffer.append(chunk)
        }
    }
}
// `stream` forwards raw bytes. A record is whole only once its newline reaches the app, and
// the TS decoder owns UTF-8 and JSON validation, so nothing here inspects or trims the input.
// Chunks are bounded; the runner reads the next one only after the previous reply.
final class CanvasChunkReader {
    static let limit = 16 * 1024
    private var remainder = Data()
    private let read: () throws -> Data
    init(read: @escaping () throws -> Data = { try FileHandle.standardInput.read(upToCount: CanvasChunkReader.limit) ?? Data() }) { self.read = read }
    /// Empty data means end of input.
    func next() throws -> Data {
        if remainder.isEmpty {
            let chunk = try read()
            guard chunk.count <= 1024 * 1024 else { throw CLIUsageError("canvas: input read exceeds 1 MiB") }
            remainder = chunk
        }
        let chunk = Data(remainder.prefix(Self.limit)); remainder.removeFirst(chunk.count)
        return chunk
    }
}
struct CanvasRunnerHooks {
    let send: (FleetRequest) -> Int
    let expect: (Int, @escaping (ServerFrame) -> Void) -> Void
    let out: (String) -> Void
    let err: (String) -> Void
    let finish: (Int32) -> Void
    let schedule: (TimeInterval, @escaping () -> Void) -> Void
}
final class CanvasCommandRunner {
    private struct StreamReply { var lines: [String]; var pending: Int; var state: String; var committed: Int; var rejected: Int; var refused: Int; var halted: Int }
    private let command: CanvasCommand
    private let session: UUID?
    private let hooks: CanvasRunnerHooks
    private let reader: CanvasLineReader
    private let chunks: CanvasChunkReader
    private let streamId: String
    private var seq = 0
    private var sentEnd = false
    private var pendingCID: Int?
    private var finished = false
    init(command: CanvasCommand, session: UUID?, hooks: CanvasRunnerHooks, reader: CanvasLineReader = CanvasLineReader(),
         chunks: CanvasChunkReader = CanvasChunkReader(), streamId: String = UUID().uuidString.lowercased()) {
        self.command = command; self.session = session; self.hooks = hooks; self.reader = reader; self.chunks = chunks; self.streamId = streamId
    }
    func start() {
        if command.operation == "stream" { nextChunk(); return }
        if command.json == "-" { nextLine(); return }
        if let json = command.json, json.utf8.count > CanvasLineReader.limit { return fail("canvas command exceeds 1 MiB", code: 64) }
        send(command.json)
    }
    // `apply ID -` reads exactly one complete line.
    private func nextLine() {
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try self.reader.next() }
            self.hooks.schedule(0) {
                guard !self.finished else { return }
                switch result {
                case .success(let line):
                    guard let line else { self.finished = true; self.hooks.finish(0); return }
                    self.send(line)
                case .failure(let error): self.fail(String(describing: error), code: 64)
                }
            }
        }
    }
    private func nextChunk() {
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try self.chunks.next() }
            self.hooks.schedule(0) {
                guard !self.finished else { return }
                switch result {
                case .success(let data) where data.isEmpty: self.sentEnd = true; self.sendStream(#""end":true"#)
                case .success(let data): self.sendStream(#""data":"\#(data.base64EncodedString())""#)
                case .failure(let error): self.fail(String(describing: error), code: 64)
                }
            }
        }
    }
    private func sendStream(_ action: String) {
        seq += 1
        send(#"{"v":1,"stream":"\#(streamId)","seq":\#(seq),\#(action)}"#)
    }
    private func send(_ json: String?) {
        // Creating for an intake never names a tab: the intake is the owner.
        let origin = command.operation == "create" && command.intake == nil ? session : nil
        let requestCID = hooks.send(.canvas(WireCanvasRequest(operation: command.operation, canvasId: command.canvasId, session: origin, json: json,
            intake: command.intake, visual: command.visual, checkpointId: command.checkpointId, out: command.out,
            screens: command.screens.isEmpty ? nil : command.screens, viewports: command.viewports.isEmpty ? nil : command.viewports, after: command.after, limit: command.limit, player: command.player ? true : nil)))
        pendingCID = requestCID
        hooks.expect(requestCID) { frame in
            guard !self.finished, self.pendingCID == requestCID else { return }
            self.pendingCID = nil
            switch frame {
            case .canvas(_, let json):
                if self.command.operation == "stream" { self.streamReply(json) }
                else { self.hooks.out(json); self.finished = true; self.hooks.finish(0) }
            case .err(_, let code, let message): self.fail("\(code): \(message ?? "Canvas refused the request")", code: 1)
            default: self.fail("unexpected Canvas reply", code: 1)
            }
        }
        hooks.schedule(30) { if !self.finished && self.pendingCID == requestCID { self.fail("canvas request timed out; resend unacknowledged records with the same IDs", code: 1) } }
    }
    private func parse(_ json: String) -> StreamReply? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], let lines = object["lines"] as? [String],
              let pending = object["pending"] as? Int, let state = object["state"] as? String, let counts = object["counts"] as? [String: Int] else { return nil }
        return StreamReply(lines: lines, pending: pending, state: state, committed: counts["committed"] ?? 0, rejected: counts["rejected"] ?? 0, refused: counts["refused"] ?? 0, halted: counts["halted"] ?? 0)
    }
    // Every result line is printed, including those around a rejected record.
    private func streamReply(_ json: String) {
        guard let reply = parse(json) else { return fail("unexpected Canvas stream reply", code: 1) }
        reply.lines.forEach(hooks.out)
        let failures = reply.rejected + reply.refused + reply.halted
        let summary = "\(reply.committed) committed, \(reply.rejected) rejected, \(reply.refused) refused" + (reply.halted > 0 ? ", \(reply.halted) halted" : "")
        if reply.state == "halted" {
            // A stale or uncertain base: stop reading. Resend from the first unacknowledged record ID in a new stream.
            finished = true; hooks.err("flightdeck: stream halted (\(summary)); resend unacknowledged records with the same IDs in a new stream"); hooks.finish(1); return
        }
        if reply.pending > 0 { sendStream(#""drain":true"#); return }
        if sentEnd || reply.state == "closed" {
            finished = true
            if failures > 0 { hooks.err("flightdeck: stream finished: \(summary)") }
            hooks.finish(failures > 0 ? 1 : 0); return
        }
        nextChunk()
    }
    private func fail(_ message: String, code: Int32) { guard !finished else { return }; finished = true; hooks.err("flightdeck: \(message)"); hooks.finish(code) }
}
