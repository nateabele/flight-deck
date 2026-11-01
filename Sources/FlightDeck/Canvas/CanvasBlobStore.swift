import Foundation
import CryptoKit
import Darwin

// One store is scoped to one registered canvas. Directory-relative no-follow I/O pins the
// authorized root even if a path is replaced, and never follows a producer-selected path.
final class CanvasBlobStore {
    private let directory: Int32
    static let limit = 16 * 1024 * 1024
    static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    static func validHash(_ s: String) -> Bool { s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw CanvasStorageError.invalid("blob root") }
    }
    deinit { close(directory) }
    func put(_ bytes: Data) throws -> String {
        guard bytes.count <= Self.limit else { throw CanvasStorageError.invalid("blob limit") }
        let hash = Self.hash(bytes)
        if let existing = try? get(hash), existing == bytes { return hash }
        let temporary = ".pending-" + UUID().uuidString
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CanvasStorageError.invalid("blob create") }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw CanvasStorageError.invalid("blob write") }; offset += n
            }
        }
        guard fsync(fd) == 0, renameat(directory, temporary, directory, hash) == 0, fsync(directory) == 0 else { throw CanvasStorageError.invalid("blob sync") }
        return hash
    }
    /// A blob's size without reading it (a regular file named by its hash, inside the pinned root).
    func size(of hash: String) throws -> Int {
        guard Self.validHash(hash) else { throw CanvasStorageError.invalid("blob hash/path") }
        let fd = openat(directory, hash, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CanvasStorageError.missingBlob }; defer { close(fd) }
        var info = stat(); guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw CanvasStorageError.invalid("blob type/size") }
        return Int(info.st_size)
    }
    func get(_ hash: String) throws -> Data {
        guard Self.validHash(hash) else { throw CanvasStorageError.invalid("blob hash/path") }
        let fd = openat(directory, hash, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CanvasStorageError.missingBlob }; defer { close(fd) }
        var info = stat(); guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= Self.limit else { throw CanvasStorageError.invalid("blob type/size") }
        var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw CanvasStorageError.invalid("blob read") }
            if n == 0 { break }; bytes.append(contentsOf: buffer.prefix(n))
            guard bytes.count <= Self.limit else { throw CanvasStorageError.invalid("blob limit") }
        }
        guard Self.hash(bytes) == hash else { throw CanvasStorageError.invalid("corrupt blob") }; return bytes
    }
}
