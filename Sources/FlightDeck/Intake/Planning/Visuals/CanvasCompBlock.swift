import AppKit
import IntakeKit
import SwiftUI

// A comp revision in a plan's visual block (spec §8, P2b): the block's body is the canvas's own attachment view
// (`CanvasAttachmentView`) mounted read-only at the revision's exact checkpoint, with the restricted edit mode (text, and
// the block's own state and size switches) and the annotation mode for pins. The app only appends commands: a saved edit
// is `ThreadCommand.compEdited` and the pins are `ThreadCommand.pins`; ThreadRunner writes the revision and `pins.json`.

/// What the blocks need of the app for comps. Set once by the app (`FlightDeckApp`), replaced in tests.
@MainActor enum CanvasCompHost {
    /// The app's canvas. Without one a comp block shows its stored pictures only.
    static weak var engine: CanvasAttachmentEngine?
    static var enabled: () -> Bool = { CanvasPreferences.isEnabled() }
    /// The human saved a text edit under a staging checkpoint (or sent a failed one again): ThreadRunner gives it its revision.
    static var onEdited: ((CanvasArtifact) -> Void)?
    /// The command for a saved edit: a staged one names its staging checkpoint and the revision it
    /// was made from, and ThreadRunner gives it its number (NEW-1).
    static func editedCommand(_ artifact: CanvasArtifact, thread: ThreadID) -> ThreadCommand {
        let staged = CanvasArtifact.isStaging(artifact.checkpointID, visualID: artifact.visualID, parent: artifact.revision)
        return .compEdited(thread, visualID: artifact.visualID, revision: artifact.revision, staged: staged ? artifact.checkpointID : nil)
    }
    /// "Discard edit" on a failed staged edit (intake, visual, staging id): ThreadRunner drops its failure.
    static var onDiscard: ((UUID, String, String) -> Void)?
    /// The pins on a revision, as the canvas has them now.
    static var onPins: ((CanvasArtifact, [VisualPin]) -> Void)?
    /// The pins last handed on, per revision, this launch.
    private static var lastPins: [String: [VisualPin]] = [:]

    /// The revision's `canvas.ref.json`, read through the store like every other file of it, when it is consistent.
    static func artifact(_ revision: VisualRevision, store: any VisualStoreReading) -> CanvasArtifact? {
        guard revision.manifest.files.contains(where: { $0.path == CanvasCompFiles.ref }),
              let slice = store.read(revision.id, r: revision.r, name: CanvasCompFiles.ref, offset: 0, limit: 64 * 1024),
              let artifact = try? JSONDecoder().decode(CanvasArtifact.self, from: slice.data),
              artifact.visualID == revision.id.rawValue, artifact.revision == revision.r, (try? artifact.validate()) != nil else { return nil }
        return artifact
    }

    /// Reads the revision's annotations from the canvas and hands them on as its pins (`annotation.list`, §8 "Pins").
    static func mirrorPins(_ artifact: CanvasArtifact) async {
        guard let engine, let onPins else { return }
        do {
            let inspect = CanvasJSON.object([("kind", .string("checkpoint.inspect")), ("checkpointId", .string(artifact.checkpointID))]).json
            let inspected = try CanvasJSON.parse(Data(try await engine.send(canvasID: artifact.canvasID, json: inspect).utf8), maxBytes: 32 * 1024 * 1024)
            guard let subject = inspected["checkpoint"]?["revision"]?.text else { return }
            let list = try await engine.send(canvasID: artifact.canvasID, json: #"{"kind":"annotation.list"}"#)
            guard let pins = VisualPins.fromAnnotationList(Data(list.utf8), revision: artifact.revision, subjectRevision: subject) else { return }
            // Only a changed list is appended: every comment and every entry into Comment mode would otherwise add a line.
            let key = "\(artifact.intakeID)|\(artifact.checkpointID)"
            guard lastPins[key] != pins.pins else { return }
            lastPins[key] = pins.pins
            onPins(artifact, pins.pins)
        } catch {}
    }
}

/// The block's choice of mode, state and size, shared with the hosted SwiftUI body.
@MainActor final class CanvasCompBlockState: ObservableObject {
    @Published var mode: CanvasAttachmentMode = .readOnly
    @Published var screen = ""
    @Published var viewport = ""
}

/// The comp body inside a visual block. The block's header carries the state, size and mode controls, so the
/// attachment's own pickers are hidden.
struct CanvasCompBlockBody: View {
    let artifact: CanvasArtifact
    @ObservedObject var state: CanvasCompBlockState
    let onSave: (CanvasArtifact) -> Void
    let onComment: () -> Void
    /// Names the next save's staging checkpoint (NEW-1): a new one after every save, so a second
    /// edit never reuses the first's id.
    @State private var token = Self.newToken()
    static func newToken() -> String { String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)) }

    var body: some View {
        CanvasAttachmentView(artifact: artifact, mode: $state.mode, screen: $state.screen, viewport: $state.viewport,
                             nextCheckpointID: CanvasArtifact.stagingCheckpointID(visualID: artifact.visualID, parent: artifact.revision, token: token),
                             onSave: { saved in onSave(saved); token = Self.newToken() }, showsPickers: false, onComment: onComment)
            .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

extension CanvasAttachmentMode {
    /// The block header's segment titles, in `allModes` order.
    static let allModes: [CanvasAttachmentMode] = [.readOnly, .edit, .annotate]
    var segmentTitle: String {
        switch self {
        case .readOnly: "View"
        case .edit: "✎ Edit text"
        case .annotate: "Comment"
        }
    }
}

extension VisualBlockModel {
    /// The checkpoint whose recorded block states a plan view reads: none for the editable head plan, which shows the
    /// visuals as they are now (`block.json`, so a saved comp edit shows as soon as ThreadRunner lands it), and the
    /// checkpoint's own record for an older plan, which shows its visuals as they were then (§7).
    static func blocksCheckpoint(shown: Int, editable: Bool) -> Int? { editable ? nil : shown }

    /// A single comp flow with several screens: its filmstrip slot shows a storyboard strip of the screens (spec §8).
    var hasStoryboard: Bool {
        let reps = representations
        guard reps.count == 1, let rep = reps.first else { return false }
        return VisualRenderer.of(rep.revision.manifest) == .canvas && rep.revision.manifest.kind == "comp.flow" && rep.revision.manifest.states.count > 1
    }
}
