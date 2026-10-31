import Foundation

/// The durable reference to one revision of a comp: which canvas document, on which branch, at which retained
/// checkpoint. It is the native model of `canvas.ref.json` and is never a URL, so it survives restarts and moves.
///
/// One visual has one canvas; each revision of the visual is a checkpoint in it, named `<visualID>-r<n>`. `branchID`
/// is kept because a restore followed by an edit continues on a new branch.
struct CanvasArtifact: Codable, Equatable {
    static let authors: Set<String> = ["thread", "round", "you"]
    var canvasID: String
    var documentID: String
    var branchID: String
    var checkpointID: String
    var screens: [String]
    var viewports: [String]
    /// `thread`, `round` or `you`.
    var createdBy: String
    var intakeID: UUID
    var visualID: String
    var revision: Int

    /// The checkpoint ID a producer chooses for revision `n` of a visual.
    static func checkpointID(visualID: String, revision: Int) -> String { "\(visualID)-r\(revision)" }
    /// Visual IDs become part of checkpoint IDs and file names, so they are short words.
    static func isSafeID(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.first.map { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) } == true
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }
    /// Throws unless the reference is internally consistent: a known author, a safe visual ID and a checkpoint named for its revision.
    func validate() throws {
        guard Self.authors.contains(createdBy), Self.isSafeID(visualID), revision >= 1,
              checkpointID == Self.checkpointID(visualID: visualID, revision: revision),
              screens.allSatisfy(Self.isSafeID), viewports.allSatisfy(Self.isSafeID), !canvasID.isEmpty, !documentID.isEmpty, !branchID.isEmpty else {
            throw CanvasControlError(code: "artifact_invalid", message: "The canvas artifact is not consistent: author, visual ID, revision and checkpoint ID must agree.")
        }
    }
}
