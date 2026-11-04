import Foundation

/// Makes a canvas comp revision for a kind whose provider declares `output = "canvas"` (spec §8, P2b).
/// ProviderHost calls it from ThreadRunner; nil means comps are unavailable on this build.
public protocol CanvasCompMaking: Sendable {
    /// `draft` holds the agent's canvas NDJSON (the kind's entry file) and `visual.json`. On success
    /// the draft also holds `canvas.ref.json`, `export/` and the snapshot PNGs, and the result names
    /// the comp's states, sizes and the export entry page.
    func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult
    /// One agent attempt (R3-1): streamed onto `attempt.base` and retained under `attempt.staging`,
    /// exported and snapshotted into the draft for validation; never `<visual>-r<n>`.
    func makeAttempt(intake: UUID, attempt: CanvasCompAttempt, draft: URL) async throws -> CanvasCompResult
    /// The validated attempt kept as revision `revision`, with its export, snapshots and reference made
    /// from `<visual>-r<n>`. `CanvasCompError.taken` when another writer holds that number.
    func keep(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async throws -> CanvasCompResult
}

extension CanvasCompMaking {
    public func makeAttempt(intake: UUID, attempt: CanvasCompAttempt, draft: URL) async throws -> CanvasCompResult {
        throw CanvasCompError.failed("this canvas makes no agent comps")
    }
    public func keep(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async throws -> CanvasCompResult {
        throw CanvasCompError.failed("this canvas makes no agent comps")
    }
}

/// Whether agents make canvas comps. They wait for the canvas's atomic stream (NEW-7): today a restore
/// or a `del` tombstones node ids, so an agent's retry can't add its ids again. Until then every
/// `output = "canvas"` kind is offered as unavailable, with `reason`, in the agents' catalogue, the
/// round gates and the triage offer; humans still edit and comment on comps (stream D's path). The
/// attempt, base and keep machinery below stays, behind this one gate.
public enum AgentComps {
    public static let available = false
    public static let reason = "comps from agents arrive with the canvas's atomic stream"
}

/// An agent's attempt at a comp (R3-1, R3-2): what the runner, never the agent, says about it.
public struct CanvasCompAttempt: Equatable, Sendable {
    public var visualID: String
    /// The checkpoint every attempt goes back to before it streams (NEW-5, NEW-6): `<visual>-r<n>` of the
    /// newest comp the agent was shown, or the job's anchor.
    public var base: String
    /// `base` is this job's anchor: retained at the canvas head the first time, found after that.
    public var anchors: Bool
    /// `<visual>-job-<job>-a<k>`: where the attempt is retained until it validates.
    public var staging: String
    /// `thread` or `round`.
    public var author: String
    public init(visualID: String, base: String, anchors: Bool = false, staging: String, author: String) {
        self.visualID = visualID; self.base = base; self.anchors = anchors; self.staging = staging; self.author = author
    }
    public static func stagingID(visualID: String, job: String, attempt: Int) -> String { "\(visualID)-job-\(job)-a\(attempt)" }
    /// Where a job with no comp to build on anchors the canvas head before attempt 1.
    public static func anchorID(visualID: String, job: String) -> String { "\(visualID)-job-\(job)-base" }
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
