// Sources/FlightDeck/Cloud/KnownProjects.swift
import Foundation

/// Every project directory Flight Deck has ever opened, with when it was last used. Persisted
/// beside the session snapshot so it outlives the sidebar: closing a project must not make its
/// checkout invisible to cloud-session teleporting.
final class KnownProjects: @unchecked Sendable {
    private struct Entry: Codable {
        var path: String
        var lastUsed: Date
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var entries: [String: Date]

    /// - Parameter directory: where `known-projects.json` lives. Defaults to the session
    ///   snapshot's directory; injectable so tests get a temp dir.
    init(directory: URL = FileSessionPersistence.defaultDirectory()) {
        fileURL = directory.appendingPathComponent("known-projects.json", isDirectory: false)
        let stored = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: fileURL))) ?? []
        entries = Dictionary(stored.map { ($0.path, $0.lastUsed) }, uniquingKeysWith: max)
    }

    /// Notes that `path` was used at `date`. Keeps the later of two dates for the same path.
    func record(_ path: String, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        entries[path] = max(entries[path] ?? .distantPast, date)
        persist()
    }

    /// A folder the user picked by hand (the folder picker), used just now.
    func remember(_ path: String) {
        record(path, at: Date())
    }

    var all: [(path: String, lastUsed: Date)] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map { (path: $0.key, lastUsed: $0.value) }
    }

    /// Caller holds `lock`.
    private func persist() {
        let stored = entries.map { Entry(path: $0.key, lastUsed: $0.value) }.sorted { $0.path < $1.path }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }
}
