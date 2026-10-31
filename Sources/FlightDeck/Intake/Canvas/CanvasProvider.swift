import Foundation
import FleetKit

// The native side of the bundled `fd.comp.canvas` provider: which provider draws a comp, and how a comp's canvas is
// made and referenced. Native maps identities and forwards commands; the TypeScript engine owns every document and
// history decision. Planning v2's `ProviderHost` calls this; nothing in this branch does yet, so nothing changes for
// anyone until that lands AND the switch below is on.

extension CanvasPreferences {
    /// The rollout switch for comps. Off unless the user (or a release that finished parity) turns it on, and separate from
    /// `enabledKey`: Canvas can be on for agents while comps still use the old path.
    static let compsProviderKey = "FlightDeckCanvasCompsProvider"
    static func isCompsProviderOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: compsProviderKey) }
}

/// What `CanvasProvider` needs of the app: the in-process canvas operations.
@MainActor protocol CanvasProviderBackend: AnyObject {
    func request(_ request: WireCanvasRequest) async throws -> String
}
extension CanvasControl: CanvasProviderBackend {
    func request(_ request: WireCanvasRequest) async throws -> String { try await appRequest(request) }
}

enum CanvasProviderOutcome: Equatable {
    /// The visual is drawn by the canvas engine, in this canvas.
    case canvas(canvasID: String, documentID: String)
    /// The old path draws it, and why. Legacy behavior is exactly what it was without this provider.
    case legacy(reason: Reason)
    enum Reason: String, Equatable {
        case rolloutOff = "rollout_off"
        case canvasDisabled = "canvas_disabled"
        case appAbsent = "app_absent"
        case engineNotReady = "engine_not_ready"
        case engineFailed = "engine_failed"
        case versionMissing = "version_missing"
        case refused = "refused"
    }
}

@MainActor struct CanvasProvider {
    /// What a visual job says when the app is not running: it fails with this and never waits silently.
    static let appAbsent = "open Flight Deck to make comps"
    let backend: CanvasProviderBackend?
    let rolloutOn: () -> Bool
    let canvasEnabled: () -> Bool
    /// How long a newly made canvas may take to become ready before the legacy provider is used.
    struct Readiness { var attempts = 40; var interval: TimeInterval = 0.25 }
    let readiness: Readiness
    init(backend: CanvasProviderBackend?, readiness: Readiness = Readiness(), rolloutOn: @escaping () -> Bool = { CanvasPreferences.isCompsProviderOn() }, canvasEnabled: @escaping () -> Bool = { CanvasPreferences.isEnabled() }) {
        self.backend = backend; self.readiness = readiness; self.rolloutOn = rolloutOn; self.canvasEnabled = canvasEnabled
    }

    /// The decision before anything is asked of the engine. The switch is the first test, so with it off no canvas is ever created.
    var decision: CanvasProviderOutcome.Reason? {
        if !rolloutOn() { return .rolloutOff }
        if !canvasEnabled() { return .canvasDisabled }
        if backend == nil { return .appAbsent }
        return nil
    }

    /// The canvas for one visual of an intake, made if needed (the same one every time). Only a READY engine is a usable provider:
    /// create answers with the canvas's metadata even when its engine failed to start, so the state is read, a loading or replaying
    /// engine is waited for (bounded), and anything that cannot draw the comp falls back to the legacy provider instead of failing the round.
    func canvas(intake: UUID, visual: String) async -> CanvasProviderOutcome {
        if let reason = decision { return .legacy(reason: reason) }
        do {
            let reply = try CanvasJSON.parse(Data(try await backend!.request(WireCanvasRequest(operation: "create", intake: intake, visual: visual)).utf8))
            guard let canvas = reply["canvasId"]?.text, let document = reply["documentId"]?.text, let state = reply["state"]?.text else { return .legacy(reason: .refused) }
            switch Self.stage(of: state) {
            case .ready: return .canvas(canvasID: canvas, documentID: document)
            case .unusable(let reason): return .legacy(reason: reason)
            case .waiting:
                for _ in 0..<readiness.attempts {
                    try? await Task.sleep(nanoseconds: UInt64(readiness.interval * 1_000_000_000))
                    let status = try CanvasJSON.parse(Data(try await backend!.request(WireCanvasRequest(operation: "status", canvasId: canvas)).utf8))
                    switch Self.stage(of: status["state"]?.text ?? "") {
                    case .ready: return .canvas(canvasID: canvas, documentID: document)
                    case .unusable(let reason): return .legacy(reason: reason)
                    case .waiting: continue
                    }
                }
                return .legacy(reason: .engineNotReady)
            }
        } catch let error as CanvasControlError { return .legacy(reason: Self.reason(error.code)) }
        catch { return .legacy(reason: .refused) }
    }
    private enum Stage { case ready, waiting, unusable(CanvasProviderOutcome.Reason) }
    private static func stage(of state: String) -> Stage {
        switch state {
        case "ready": return .ready
        case "loading", "replaying": return .waiting
        case "failed": return .unusable(.engineFailed)
        case "disabled": return .unusable(.canvasDisabled)
        default: return .unusable(.refused)   // stopped, or a state this build does not know
        }
    }

    static func reason(_ code: String) -> CanvasProviderOutcome.Reason {
        switch code {
        case "canvas_disabled": return .canvasDisabled
        case "engine_not_ready": return .engineNotReady
        case "version_missing": return .versionMissing
        default: return .refused
        }
    }

    /// The durable reference to a retained checkpoint of a comp, read from the engine (never assembled from a URL).
    func artifact(canvasID: String, documentID: String, checkpointID: String, createdBy: String, intake: UUID, visual: String, revision: Int) async throws -> CanvasArtifact {
        guard let backend else { throw CanvasControlError(code: "app_absent", message: CanvasProvider.appAbsent) }
        let list = try CanvasJSON.parse(Data(try await backend.request(WireCanvasRequest(operation: "apply", canvasId: canvasID, json: #"{"kind":"checkpoint.list"}"#)).utf8), maxBytes: 32 * 1024 * 1024)
        guard let entry = list["checkpoints"]?.list?.first(where: { $0["id"]?.text == checkpointID }), let branch = entry["branchId"]?.text else {
            throw CanvasControlError(code: "checkpoint_missing", message: "No checkpoint named \(checkpointID).")
        }
        let artifact = CanvasArtifact(canvasID: canvasID, documentID: documentID, branchID: branch, checkpointID: checkpointID,
            screens: entry["screens"]?.list?.compactMap { $0["id"]?.text } ?? [], viewports: entry["viewports"]?.list?.compactMap { $0["id"]?.text } ?? [],
            createdBy: createdBy, intakeID: intake, visualID: visual, revision: revision)
        try artifact.validate()
        return artifact
    }
}
