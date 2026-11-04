import CryptoKit
import Foundation

/// How a final revision gets its snapshots (spec §8, wave 2). WebKit draws them, so the app does
/// (`VisualRenderHost`), and ThreadRunner never runs WebKit. But ThreadRunner is the only writer of
/// `visuals/`. So the app draws into its own inbox, `<intake>/visual-snapshots/<id>/r<n>/`, and
/// appends `ThreadCommand.snapshots`; ThreadRunner checks each picture and adds it to the
/// revision, listed in its manifest.
///
/// **A revision gains its snapshots once and changes no other byte.** Snapshots are the one thing
/// §8 adds to a final revision: no file already listed is touched, so a phone's cache of
/// `(visual, revision, path)` stays right, and nothing but `snapshot@<state>-<size>.png` names the
/// manifest's own plan calls for (`VisualSnapshotPlan`) is ever taken.
public enum VisualSnapshotInbox {
    public static let folderName = "visual-snapshots"

    public static func directory(_ id: VisualID, r: Int, intakeDirectory: URL) -> URL {
        intakeDirectory.appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(id.rawValue, isDirectory: true).appendingPathComponent("r\(r)", isDirectory: true)
    }

    /// The snapshots revision `r`'s manifest calls for that it does not list yet: what the app
    /// still has to draw. Empty for a revision that has them all, or none.
    public static func missing(_ revision: VisualRevision) -> [VisualSnapshotKey] {
        let listed = Set(revision.manifest.files.map(\.path))
        return VisualSnapshotPlan.keys(for: revision.manifest).filter { !listed.contains($0.fileName) }
    }

    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Moves the inbox's pictures into revision `r` and lists them in its manifest. ThreadRunner
    /// only. A picture that is not a PNG, is a link, or is over the size limit is left out; the
    /// inbox is emptied either way, so a bad drawing is drawn again on the app's next look.
    public static func accept(_ id: VisualID, r: Int, intakeDirectory: URL) throws {
        let inbox = directory(id, r: r, intakeDirectory: intakeDirectory)
        defer { try? FileManager.default.removeItem(at: inbox) }
        // Under the visual's lock: the manifest is read, extended and written whole (A2-6).
        try VisualLock.with(id, intakeDirectory: intakeDirectory) {
            try acceptLocked(id, r: r, inbox: inbox, intakeDirectory: intakeDirectory)
        }
    }

    private static func acceptLocked(_ id: VisualID, r: Int, inbox: URL, intakeDirectory: URL) throws {
        let store = DiskVisualStore(intakeDirectory: intakeDirectory)
        guard var revision = store.revision(id, r: r) else { return }
        let folder = TapeStore(intakeDirectory: intakeDirectory).revisionDirectory(id, r: r)
        var added = false
        for key in missing(revision) {
            let from = inbox.appendingPathComponent(key.fileName)
            guard let values = try? from.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size > 8, size <= VisualStoreLimits.maxFileBytes,
                  let data = try? Data(contentsOf: from), Array(data.prefix(8)) == pngSignature else { continue }
            // Never past §18's limits for a revision (A2-11): the phone refuses a revision over 10 MB
            // or 64 files, and one it had accepted must not become one it refuses.
            let total = revision.manifest.files.reduce(Int64(0)) { $0 + $1.size } + Int64(data.count)
            guard total <= Int64(VisualStoreLimits.maxFileBytes), revision.manifest.files.count < VisualDraftValidator.maxFiles else {
                FileHandle.standardError.write(Data("snapshot \(key.fileName) of \(id.rawValue) r\(r) left out: over the revision limits\n".utf8))
                continue
            }
            try data.write(to: folder.appendingPathComponent(key.fileName), options: .atomic)
            revision.manifest.files.append(VisualFileEntry(path: key.fileName, size: Int64(data.count),
                                                           sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()))
            added = true
        }
        guard added else { return }
        try IntakeJSON.encoder.encode(revision.manifest).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
    }
}
