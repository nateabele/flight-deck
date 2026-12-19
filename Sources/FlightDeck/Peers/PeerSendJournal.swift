import CryptoKit
import Darwin
import Foundation

/// What `PeerSendDeduper` keeps of a send whose outcome is unknown, so that the same command sent
/// again after the app restarted still goes out under the same ids. The ids alone: never the text.
struct PeerSendJournal {
    struct Record: Codable, Equatable {
        var key: String, message: String, subscription: String, at: Date, once: Bool
    }
    let directory: URL

    /// The send, as a name that gives nothing of it away.
    static func digest(_ key: PeerSendDeduper.Key) -> String {
        var bytes = Data()
        for part in [key.source.uuidString, key.target, key.notifyWhenIdle ? "1" : "0", key.message] {
            bytes.append(contentsOf: Array(part.utf8)); bytes.append(0)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Records no older than `cutoff`, by digest; nil when another process holds the lock.
    func load(since cutoff: Date) -> [String: Record]? {
        guard let lock = locked() else { return nil }
        defer { close(lock) }
        return Dictionary(read().filter { $0.at > cutoff }.map { ($0.key, $0) }) { $1 }
    }

    /// Replaces the record of one send, or removes it with `nil`. False when the disk refused.
    /// Under a lock, and on what is there at that moment: another copy of the app may have written.
    func update(_ key: String, to record: Record?, since cutoff: Date) -> Bool {
        guard let lock = locked() else { return false }
        defer { close(lock) }
        var records = read().filter { $0.at > cutoff && $0.key != key }
        if let record { records.append(record) }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(records).write(to: file, options: .atomic)
            return chmod(file.path, 0o600) == 0
        } catch { return false }
    }

    private var file: URL { directory.appendingPathComponent("sends.json") }

    private func read() -> [Record] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? Data(contentsOf: file)).flatMap { try? decoder.decode([Record].self, from: $0) } ?? []
    }

    /// The descriptor of the lock, held until it is closed. Nil when there is no folder to keep it in,
    /// or when another process holds the lock for the whole of a few short tries (about 20 ms): this
    /// runs on the main actor, and a process that is stopped never lets go.
    private func locked() -> Int32? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("sends.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        for attempt in 0..<5 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
            if attempt < 4 { usleep(5_000) }
        }
        close(fd)
        return nil
    }
}
