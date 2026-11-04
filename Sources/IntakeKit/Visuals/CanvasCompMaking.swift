import Foundation

/// Makes a canvas comp revision for a kind whose provider declares `output = "canvas"` (spec §8, P2b).
/// ProviderHost calls it from ThreadRunner; nil means comps are unavailable on this build.
public protocol CanvasCompMaking: Sendable {
    /// `draft` holds the agent's canvas NDJSON (the kind's entry file) and `visual.json`. On success
    /// the draft also holds `canvas.ref.json`, `export/` and the snapshot PNGs, and the result names
    /// the comp's states, sizes and the export entry page.
    func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult
}

public struct CanvasCompResult: Codable, Equatable, Sendable {
    public var states: [String]
    public var sizes: [String]
    /// Path inside the draft, e.g. `export/root@desktop.html`.
    public var entry: String
    public init(states: [String], sizes: [String], entry: String) {
        self.states = states; self.sizes = sizes; self.entry = entry
    }
}

public enum CanvasCompError: Error, Equatable, Sendable {
    case appNotRunning
    case canvasDisabled
    case failed(String)
    /// `<visual>-r<n>` is in the canvas already, made by another edit: the number is taken.
    case taken(String)
}
