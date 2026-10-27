import Foundation

// Opaque semantic JSON stays a string: Foundation keyed dictionaries normalize distinct
// Unicode keys. Canvas types and document semantics do not belong in the shared iOS wire.
public struct WireCanvasRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let operation: String
    public let canvasId: String?
    public let session: UUID?
    public let json: String?
    public init(version: Int = 1, operation: String, canvasId: String? = nil, session: UUID? = nil, json: String? = nil) {
        self.version = version; self.operation = operation; self.canvasId = canvasId; self.session = session; self.json = json
    }
    public var isReadOnly: Bool { ["read", "export", "status"].contains(operation) }
}
