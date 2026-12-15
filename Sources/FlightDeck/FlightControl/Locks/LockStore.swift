import CryptoKit
import Foundation
import IntakeKit
import OSLog

/// The lock tables on disk, one small file per project: `<root>/locks/<16 hex of SHA-256(project)>.json`,
/// holding `{"v":1,"project":…,"locks":[…],"landings":[…]}`. `root` is the directory `swarms.json` is in.
@MainActor
final class LockStore {
    /// The `v` this build writes and understands.
    nonisolated static let fileVersion = 1
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "locks")

    private struct File: Codable {
        var v: Int
        var project: String
        var locks: [LockEntry]
        /// Left out when there is none. An app from before landings reads the file without it, so `v` is the same.
        var landings: [LandingHold]?

        init(_ table: LockTable, project: String) {
            v = LockStore.fileVersion; self.project = project; locks = table.entries
            landings = table.holds.isEmpty ? nil : table.holds
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            v = try c.decode(Int.self, forKey: .v)
            project = try c.decode(String.self, forKey: .project)
            locks = try c.decode([LockEntry].self, forKey: .locks)
            // A landing is held again from its own record. The locks beside it have no other copy.
            landings = try? c.decodeIfPresent([LandingHold].self, forKey: .landings)
        }
    }
    private struct Version: Decodable { var v: Int }

    private let directory: URL
    private var writer: WriterLock?

    init(root: URL) { directory = root.appendingPathComponent("locks", isDirectory: true) }

    /// Whether this app instance may write the tables: it holds the `flock` on `locks/.lock`. Asked
    /// again until it does, because in an app swap the new instance starts before the old one is gone.
    var isWriter: Bool {
        if writer == nil {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            writer = WriterLock(path: directory.appendingPathComponent(".lock").path)
        }
        return writer != nil
    }

    /// Project → its table; only the writer reads. A file that does not decode, or that a newer
    /// build wrote, is moved aside: the next save would overwrite the only copy.
    func load() -> [String: LockTable] {
        guard isWriter else { return [:] }
        var tables: [String: LockTable] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            let data = (try? Data(contentsOf: url)) ?? Data()
            if let version = try? JSONDecoder().decode(Version.self, from: data), version.v > Self.fileVersion {
                moveAside(url, as: "v\(version.v)", reason: "was written by a newer Flight Deck (v\(version.v))")
            } else if let file = try? JSONDecoder().decode(File.self, from: data) {
                tables[file.project] = LockTable(file.locks, holds: file.landings ?? [])
            } else {
                moveAside(url, as: "corrupt", reason: "did not decode")
            }
        }
        return tables
    }

    /// Dates keep their full precision (no `.iso8601`, which drops fractions): the 120 s rule reads them.
    /// False when nothing was written.
    @discardableResult
    func save(_ table: LockTable, project: String) -> Bool {
        guard isWriter else { return false }
        let digest = SHA256.hash(data: Data(project.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(File(table, project: project))
                .write(to: directory.appendingPathComponent("\(digest).json"), options: .atomic)
            return true
        } catch {
            Self.logger.error("could not save locks: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Says where a swarm is live (`LiveCheckouts`). False when nothing was written.
    func saveLive(_ checkouts: Set<String>) -> Bool {
        guard isWriter else { return false }
        let url = directory.appendingPathComponent(LiveCheckouts.fileName)
        do {
            if !checkouts.isEmpty {
                try LiveCheckouts.data(checkouts).write(to: url, options: .atomic)
            } else if unlink(url.path) != 0, errno != ENOENT {
                throw CocoaError(.fileWriteUnknown)
            }
            return true
        } catch {
            Self.logger.error("could not save the live checkouts: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func moveAside(_ url: URL, as tag: String, reason: String) {
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).\(tag)-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public); moved to \(aside.lastPathComponent, privacy: .public)")
        } catch {
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public) and could not be moved aside: \(String(describing: error), privacy: .public)")
        }
    }
}

/// An exclusive, non-blocking `flock`. The kernel drops it when the process dies; `O_CLOEXEC` keeps
/// a child (every tab's shell) from holding it past that.
private final class WriterLock {
    private let fd: Int32

    init?(path: String) {
        fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
    }

    deinit { if fd >= 0 { close(fd) } }
}
