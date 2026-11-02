import CryptoKit
import Foundation

// The durable archive of a canvas (journal, request index, snapshots, references, outbox rows, receipts and every referenced blob) is
// unbounded by history, while the local control transport is one 4 MiB line. The transport bound stays. A caller that wants the archive
// names a folder (`canvas export ID --out DIR`) and native code writes it there, confined to that folder, off the main actor.

struct CanvasArchiveSummary {
    let path: String
    let bytes: Int
    let sha256: String
    let lastSeq: Int64
    let events: Int
    let blobs: Int
    var json: String {
        CanvasJSON.object([("archive", .string(path)), ("bytes", .number(Double(bytes))), ("sha256", .string(sha256)), ("lastSeq", .number(Double(lastSeq))),
                           ("events", .number(Double(events))), ("blobs", .number(Double(blobs))), ("storageVersion", .number(2))]).json
    }
}

enum CanvasArchiveWriter {
    /// What an archive is called inside `--out`: one per canvas, replaced by the next export of the same canvas.
    static func fileName(canvasId: String) -> String { "canvas-\(canvasId).archive.json" }

    /// Streams the archive of one canvas into `out`. Runs wherever it is called: the caller puts it off the main actor. The folder is
    /// opened and confined first (a symbolic link or a plain file in its place is refused; a non-empty folder is accepted only if
    /// everything in it is an earlier archive of this canvas), bytes go to a temporary file inside it, and only a complete, fsynced
    /// archive replaces the final name, so a refusal or a crash never leaves a half archive under the real name.
    static func write(store: CanvasStorage, canvasId: String, out: String, beforeOpen: (() -> Void)? = nil) throws -> CanvasArchiveSummary {
        let name = fileName(canvasId: canvasId)
        let destination = try CanvasConfinedFolder.destination(out)
        // A new or empty folder replaces nothing. Otherwise only this canvas's earlier archive is replaced, and only while it is still the file seen here.
        let folder = try CanvasConfinedFolder(out) { entries in
            guard entries.allSatisfy({ $0 == name || ($0.hasPrefix(".archive-") && $0.hasSuffix(".partial")) }) else {
                throw CanvasConfinedFolder.refuse("--out is not empty and holds more than earlier archives of this canvas; nothing was written.")
            }
            return .replaceOwned(CanvasConfinedFolder.identities(of: [name], in: destination))
        }
        var hasher = SHA256(), total = 0
        var info: (lastSeq: Int64, events: Int, blobs: Int) = (0, 0, 0)
        try folder.stream(name, beforeOpen: beforeOpen) { handle in
            info = try store.exportArchive(canvasId: canvasId) { chunk in
                try handle.write(contentsOf: chunk); hasher.update(data: chunk); total += chunk.count
            }
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return CanvasArchiveSummary(path: folder.url.appendingPathComponent(name).path, bytes: total, sha256: digest, lastSeq: info.lastSeq, events: info.events, blobs: info.blobs)
    }
}

extension CanvasConfinedFolder {
    /// Writes one file through `body`, confined like `place`, without ever holding the whole file in memory: a temporary file in the same
    /// folder, fsynced, then published by `publish` under the folder's `Authority` (an exclusive rename, replacing only what the authority names).
    ///
    /// The folder was checked when this value was made; paths can change after that, including an ancestor of `--out`, which no flag on
    /// the final component can guard. So the folder is pinned here: opened without following a link, and required to be the very directory
    /// that was checked (device and inode). Everything after that (the existing-name check, the temporary file, its publication and its
    /// cleanup) goes through that descriptor with `fstatat`/`openat`/`renameatx_np`/`unlinkat`, so no later pathname swap can redirect it.
    /// `beforeOpen` is a test seam, called after the checks and before the folder is pinned.
    func stream(_ relative: String, beforeOpen: (() -> Void)? = nil, _ body: (FileHandle) throws -> Void) throws {
        guard CanvasCheckpointExportPlan.isSafe(relative), !relative.contains("/") else { throw Self.refuse("unsafe file name") }
        guard url.appendingPathComponent(relative).standardizedFileURL.path.hasPrefix(url.path + "/") else { throw Self.refuse("a file would land outside --out") }
        let directory = try pin(beforeOpen: beforeOpen)
        defer { close(directory) }
        var info = stat()
        if fstatat(directory, relative, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT != S_IFREG { throw Self.refuse("\(relative) exists and is not a plain file") }
        let temporary = ".archive-\(UUID().uuidString).partial"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.refuse("could not create a file in --out") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try body(handle)
            try handle.synchronize(); try handle.close()
            try publish(in: directory, temporary: temporary, as: relative, relative: relative)
        } catch {
            try? handle.close(); unlinkat(directory, temporary, 0)
            throw error
        }
    }
}
