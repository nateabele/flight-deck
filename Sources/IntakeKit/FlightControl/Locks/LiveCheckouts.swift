import Foundation

/// The checkouts where an agent of a live swarm holds a task, as Flight Deck last knew: a small file
/// beside the lock tables. The commit check reads it when Flight Deck cannot be reached, and may refuse
/// only a commit in one of these. A swarm's tab keeps its `FLIGHT_DECK_SWARM` marker for as long as it
/// is open, long after its swarm is over, so the marker alone must refuse nothing.
public enum LiveCheckouts {
    /// No `.json`: in that folder, that is a lock table.
    public static let fileName = "live-checkouts"
    private static let version = 1
    private static let largest = 1 << 20

    private struct File: Codable { var v: Int; var checkouts: [String] }

    public static func data(_ checkouts: Set<String>) throws -> Data {
        try JSONEncoder().encode(File(v: version, checkouts: checkouts.sorted()))
    }

    /// Whether the file at `url` lists `checkout`. False for a file that is missing, cannot be read or
    /// is not one this build understands.
    public static func lists(_ checkout: String, at url: URL) -> Bool {
        // Not blocking, and only a file: a pipe here must not hold a commit up.
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= largest,
              let data = try? handle.readToEnd(), let file = try? JSONDecoder().decode(File.self, from: data),
              file.v == version, let wanted = real(checkout) else { return false }
        return file.checkouts.contains { real($0) == wanted }
    }

    private static func real(_ path: String) -> String? {
        guard let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        return String(cString: found)
    }
}
