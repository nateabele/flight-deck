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
    init(backend: CanvasProviderBackend?, rolloutOn: @escaping () -> Bool = { CanvasPreferences.isCompsProviderOn() }, canvasEnabled: @escaping () -> Bool = { CanvasPreferences.isEnabled() }) {
        self.backend = backend; self.rolloutOn = rolloutOn; self.canvasEnabled = canvasEnabled
    }

    /// The decision before anything is asked of the engine. The switch is the first test, so with it off no canvas is ever created.
    var decision: CanvasProviderOutcome.Reason? {
        if !rolloutOn() { return .rolloutOff }
        if !canvasEnabled() { return .canvasDisabled }
        if backend == nil { return .appAbsent }
        return nil
    }

    /// The canvas for one visual of an intake, made if needed (the same one every time). Any condition that stops the canvas engine
    /// from drawing the comp falls back to the legacy provider instead of failing the round.
    func canvas(intake: UUID, visual: String) async -> CanvasProviderOutcome {
        if let reason = decision { return .legacy(reason: reason) }
        do {
            let reply = try CanvasJSON.parse(Data(try await backend!.request(WireCanvasRequest(operation: "create", intake: intake, visual: visual)).utf8))
            guard let canvas = reply["canvasId"]?.text, let document = reply["documentId"]?.text else { return .legacy(reason: .refused) }
            if reply["state"]?.text == "disabled" { return .legacy(reason: .canvasDisabled) }
            return .canvas(canvasID: canvas, documentID: document)
        } catch let error as CanvasControlError { return .legacy(reason: Self.reason(error.code)) }
        catch { return .legacy(reason: .refused) }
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
