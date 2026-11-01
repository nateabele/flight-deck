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
    static func write(store: CanvasStorage, canvasId: String, out: String) throws -> CanvasArchiveSummary {
        let name = fileName(canvasId: canvasId)
        let folder = try CanvasConfinedFolder(out) { entries in
            guard entries.allSatisfy({ $0 == name || ($0.hasPrefix(".archive-") && $0.hasSuffix(".partial")) }) else {
                throw CanvasConfinedFolder.refuse("--out is not empty and holds more than earlier archives of this canvas; nothing was written.")
            }
        }
        var hasher = SHA256(), total = 0
        var info: (lastSeq: Int64, events: Int, blobs: Int) = (0, 0, 0)
        try folder.stream(name) { handle in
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
    /// folder, fsynced, then renamed over the final name (which must be absent or a plain file).
    func stream(_ relative: String, _ body: (FileHandle) throws -> Void) throws {
        guard CanvasCheckpointExportPlan.isSafe(relative), !relative.contains("/") else { throw Self.refuse("unsafe file name") }
        let target = url.appendingPathComponent(relative).standardizedFileURL
        guard target.path.hasPrefix(url.path + "/") else { throw Self.refuse("a file would land outside --out") }
        var info = stat()
        if lstat(target.path, &info) == 0, info.st_mode & S_IFMT != S_IFREG { throw Self.refuse("\(relative) exists and is not a plain file") }
        let temporary = url.appendingPathComponent(".archive-\(UUID().uuidString).partial")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.refuse("could not create a file in --out") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try body(handle)
            try handle.synchronize(); try handle.close()
            guard rename(temporary.path, target.path) == 0 else { throw Self.refuse("could not place \(relative) in --out") }
        } catch {
            try? handle.close(); try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
