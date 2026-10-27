import Foundation
import FleetKit

// Validate only transport shape and budgets here. Element operations, revisions, history,
// and every semantic refusal belong to the TS engine, including JSON command validation.
enum CanvasCommands {
    static let operations: Set<String> = ["create", "open", "read", "export", "apply", "status"]
    static func validate(_ request: WireCanvasRequest) throws {
        guard request.version == 1, operations.contains(request.operation) else {
            throw CanvasControlError(code: "canvas_request", message: "Unsupported Canvas transport version or operation.")
        }
        if request.operation == "create" {
            guard request.canvasId == nil, request.json == nil else { throw CanvasStorageError.invalid("create fields") }
        } else {
            guard let id = request.canvasId, !id.isEmpty, id.utf8.count <= 128, request.session == nil else { throw CanvasStorageError.invalid("canvas identity fields") }
        }
        if request.operation == "apply" {
            guard let json = request.json, json.utf8.count <= 1024 * 1024 else {
                throw CanvasControlError(code: "input_limit", message: "Canvas apply requires one complete command of at most 1 MiB.")
            }
        } else if request.json != nil { throw CanvasStorageError.invalid("unexpected semantic command") }
    }
}
