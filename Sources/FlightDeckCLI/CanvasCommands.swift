import Foundation
import FleetKit

public struct CanvasCommand: Equatable {
    public let operation: String
    public let canvasId: String?
    public let session: String?
    public let json: String?
}
enum CanvasArguments {
    static let help = """
    flightdeck canvas — persistent app-owned previews (enable in Settings → Devices)

      create [--session self|ID]   register a canvas; boot without opening a window
      open ID                     show the existing canvas window
      status ID                   lifecycle, validated engine revision and sequence
      read ID                     registration and committed replay journal (works disabled)
      export ID                   self-contained durable bytes (works disabled)
      apply ID JSON|-             apply one complete TS command; stdin requires newline
      stream ID                   bounded NDJSON; one durable acknowledgment per command

    Use status after create. engine_not_ready means no mutation was queued: retry the
    same event ID after ready. The initial document has root node "root" and branch "main";
    use engine.revision from status as baseRevision. Keep event IDs stable across retries.
    """
    static func parse(_ cursor: inout CLIArguments.Cursor) throws -> CanvasCommand {
        guard let op = cursor.optionalPositional() else {
            if let flag = cursor.nextFlag(), flag != "--help" && flag != "-h" { throw CLIUsageError("canvas: unknown flag \(flag)") }
            return CanvasCommand(operation: "help", canvasId: nil, session: nil, json: nil)
        }
        guard ["create", "open", "read", "export", "status", "apply", "stream"].contains(op) else { throw CLIUsageError("canvas: unknown operation \(op)") }
        let id = op == "create" ? nil : try cursor.requirePositional("canvas \(op) requires a canvas ID")
        let json = op == "apply" ? try cursor.requirePositional("canvas apply requires JSON or - for stdin") : nil
        var session: String?
        while let flag = cursor.nextFlag() {
            guard op == "create", flag == "--session", session == nil else { throw CLIUsageError("canvas \(op): unexpected flag \(flag)") }
            session = try cursor.require(after: flag)
        }
        return CanvasCommand(operation: op, canvasId: id, session: session, json: json)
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
struct CanvasRunnerHooks {
    let send: (FleetRequest) -> Int
    let expect: (Int, @escaping (ServerFrame) -> Void) -> Void
    let out: (String) -> Void
    let err: (String) -> Void
    let finish: (Int32) -> Void
    let schedule: (TimeInterval, @escaping () -> Void) -> Void
}
final class CanvasCommandRunner {
    private let command: CanvasCommand
    private let session: UUID?
    private let hooks: CanvasRunnerHooks
    private let reader: CanvasLineReader
    private var pendingCID: Int?
    private var finished = false
    init(command: CanvasCommand, session: UUID?, hooks: CanvasRunnerHooks, reader: CanvasLineReader = CanvasLineReader()) {
        self.command = command; self.session = session; self.hooks = hooks; self.reader = reader
    }
    func start() {
        if command.operation == "stream" || command.json == "-" { nextLine(); return }
        if let json = command.json, json.utf8.count > CanvasLineReader.limit { return fail("canvas command exceeds 1 MiB", code: 64) }
        send(command.json)
    }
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
    private func send(_ json: String?) {
        let requestCID = hooks.send(.canvas(WireCanvasRequest(operation: command.operation == "stream" ? "apply" : command.operation, canvasId: command.canvasId, session: command.operation == "create" ? session : nil, json: json)))
        pendingCID = requestCID
        hooks.expect(requestCID) { frame in
            guard !self.finished, self.pendingCID == requestCID else { return }
            self.pendingCID = nil
            switch frame {
            case .canvas(_, let json):
                self.hooks.out(json)
                if self.command.operation == "stream" { self.nextLine() }
                else { self.finished = true; self.hooks.finish(0) }
            case .err(_, let code, let message): self.fail("\(code): \(message ?? "Canvas refused the request")", code: 1)
            default: self.fail("unexpected Canvas reply", code: 1)
            }
        }
        hooks.schedule(30) { if !self.finished && self.pendingCID == requestCID { self.fail("canvas request timed out; retry the same event ID", code: 1) } }
    }
    private func fail(_ message: String, code: Int32) { guard !finished else { return }; finished = true; hooks.err("flightdeck: \(message)"); hooks.finish(code) }
}
