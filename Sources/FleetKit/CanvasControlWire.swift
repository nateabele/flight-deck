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
    /// `export` may also name `out`: the absolute folder the archive is written into, instead of coming back in the reply.
    public let out: String?
    public let screens: [String]?
    public let viewports: [String]?
    /// `read` only: the journal is returned a bounded page at a time, starting after this sequence and holding at most `limit` events.
    public let after: Int?
    public let limit: Int?
    /// `export-checkpoint` only: also write the interactive player (player.html, player.js, document.json) beside the static pages. Absent from older clients.
    public let player: Bool?
    public init(version: Int = 1, operation: String, canvasId: String? = nil, session: UUID? = nil, json: String? = nil,
                intake: UUID? = nil, visual: String? = nil, checkpointId: String? = nil, out: String? = nil,
                screens: [String]? = nil, viewports: [String]? = nil, after: Int? = nil, limit: Int? = nil, player: Bool? = nil) {
        self.version = version; self.operation = operation; self.canvasId = canvasId; self.session = session; self.json = json
        self.intake = intake; self.visual = visual; self.checkpointId = checkpointId; self.out = out
        self.screens = screens; self.viewports = viewports; self.after = after; self.limit = limit; self.player = player
    }
    /// What a read-only scope may ask. An archive written to a folder is a write to the caller's disk, so only the inline form counts.
    public var isReadOnly: Bool { ["read", "status"].contains(operation) || (operation == "export" && out == nil) }
}
