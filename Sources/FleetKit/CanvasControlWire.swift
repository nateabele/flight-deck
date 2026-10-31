import Foundation

// Opaque semantic JSON stays a string: Foundation keyed dictionaries normalize distinct
// Unicode keys. Canvas types and document semantics do not belong in the shared iOS wire.
public struct WireCanvasRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let operation: String
    public let canvasId: String?
    public let session: UUID?
    public let json: String?
    /// `create` only: the intake that owns the canvas and the visual it draws. Both or neither.
    public let intake: UUID?
    public let visual: String?
    /// `export-checkpoint` and `snapshot`: the retained checkpoint, the absolute folder to write into, and (snapshot) the
    /// screens and viewports to capture. Empty or absent means the default set.
    public let checkpointId: String?
    public let out: String?
    public let screens: [String]?
    public let viewports: [String]?
    public init(version: Int = 1, operation: String, canvasId: String? = nil, session: UUID? = nil, json: String? = nil,
                intake: UUID? = nil, visual: String? = nil, checkpointId: String? = nil, out: String? = nil,
                screens: [String]? = nil, viewports: [String]? = nil) {
        self.version = version; self.operation = operation; self.canvasId = canvasId; self.session = session; self.json = json
        self.intake = intake; self.visual = visual; self.checkpointId = checkpointId; self.out = out
        self.screens = screens; self.viewports = viewports
    }
    public var isReadOnly: Bool { ["read", "export", "status"].contains(operation) }
}
