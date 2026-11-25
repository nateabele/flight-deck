import Foundation
import FleetKit

// Validate only transport shape and budgets here. Element operations, revisions, history,
// and every semantic refusal belong to the TS engine, including JSON command validation.
enum CanvasCommands {
    static let operations: Set<String> = ["create", "open", "read", "export", "apply", "status", "stream", "export-checkpoint", "snapshot"]
    /// Visual, screen and viewport IDs: short words, safe in a file name.
    static func isSafeID(_ value: String) -> Bool { CanvasArtifact.isSafeID(value) }
    static func validate(_ request: WireCanvasRequest) throws {
        guard request.version == 1, operations.contains(request.operation) else {
            throw CanvasControlError(code: "canvas_request", message: "Unsupported Canvas transport version or operation.")
        }
        let writes = ["export-checkpoint", "snapshot"].contains(request.operation)
        guard request.player == nil || request.operation == "export-checkpoint" else { throw CanvasStorageError.invalid("player on a non-export operation") }
        if request.operation == "create" {
            guard request.canvasId == nil, request.json == nil, request.checkpointId == nil, request.out == nil, request.screens == nil, request.viewports == nil, request.after == nil, request.limit == nil,
                  (request.intake == nil) == (request.visual == nil), request.intake == nil || request.session == nil,
                  request.visual.map({ isSafeID($0) }) ?? true else { throw CanvasStorageError.invalid("create fields") }
        } else {
            guard let id = request.canvasId, !id.isEmpty, id.utf8.count <= 128, request.session == nil, request.intake == nil, request.visual == nil else { throw CanvasStorageError.invalid("canvas identity fields") }
        }
        if writes {
            guard let checkpoint = request.checkpointId, !checkpoint.isEmpty, checkpoint.utf8.count <= 128, let out = request.out, !out.isEmpty, out.utf8.count <= 1024, request.json == nil,
                  (request.screens ?? []).count <= 32, (request.viewports ?? []).count <= 16, (request.screens ?? []).allSatisfy(isSafeID), (request.viewports ?? []).allSatisfy(isSafeID),
                  request.operation == "snapshot" || (request.screens == nil && request.viewports == nil) else { throw CanvasControlError(code: "canvas_request", message: "\(request.operation) needs a checkpoint ID and an --out folder (snapshot also takes screens and viewports).") }
        } else {
            // `export` alone may name a folder for the archive (`--out`); nothing else here takes one.
            let archiveOut = request.operation == "export" ? request.out : nil
            guard request.checkpointId == nil, request.out == nil || archiveOut != nil, request.screens == nil, request.viewports == nil else { throw CanvasStorageError.invalid("unexpected export fields") }
            if let out = archiveOut { guard !out.isEmpty, out.utf8.count <= 1024 else { throw CanvasControlError(code: "canvas_request", message: "export --out needs a folder path of at most 1024 bytes.") } }
        }
        // `read` pages the journal: where to start and how many events at most.
        if request.operation == "read" {
            guard (request.after ?? 0) >= 0, (1...CanvasStorage.recoveryPageEvents).contains(request.limit ?? 1) else { throw CanvasControlError(code: "canvas_request", message: "read --after is a sequence number (0 or more) and --limit is 1 to \(CanvasStorage.recoveryPageEvents).") }
        } else { guard request.after == nil, request.limit == nil else { throw CanvasStorageError.invalid("paging fields on a non-read operation") } }
        if request.operation == "apply" {
            guard let json = request.json, json.utf8.count <= 1024 * 1024 else {
                throw CanvasControlError(code: "input_limit", message: "Canvas apply requires one complete command of at most 1 MiB.")
            }
        } else if request.operation == "stream" {
            try validateStreamEnvelope(request.json)
        } else if request.json != nil { throw CanvasStorageError.invalid("unexpected semantic command") }
    }
    /// Stream bytes are opaque here. Native checks only that one bounded JSON object arrives,
    /// with a short stream ID, a sequence number and at most one 32 KiB base64 chunk. Framing,
    /// UTF-8, JSON records and every refusal belong to the TS stream decoder.
    static func validateStreamEnvelope(_ json: String?) throws {
        guard let json, json.utf8.count <= CanvasStreamLimits.maxEnvelope, let value = try? CanvasJSON.parse(Data(json.utf8), maxBytes: CanvasStreamLimits.maxEnvelope),
              case .object = value, value["v"]?.integer == 1, let id = value["stream"]?.text, !id.isEmpty, id.utf8.count <= 64,
              let seq = value["seq"]?.integer, seq >= 1 else {
            throw CanvasControlError(code: "stream_envelope", message: "Canvas stream requires one bounded JSON envelope (at most 40 KiB).")
        }
        if let data = value["data"] { guard let text = data.text, text.utf8.count <= 32 * 1024 else { throw CanvasControlError(code: "input_limit", message: "Canvas stream chunk exceeds 32 KiB (base64).") } }
    }
}
