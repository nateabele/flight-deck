import Foundation

/// One report an agent opened, as the app remembers it: the draft while it waits, then only what
/// became of it. Kept on disk because a tab outlives the app (its agent is a detached daemon):
/// without the file, a relaunch would forget a "no" and the same tab would offer again, and a
/// draft about a crash would be lost with the crash.
struct BugReportRecord: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Sendable { case drafted, sent, declined }

    /// Dropped once the person has answered: nothing needs it again.
    struct Text: Codable, Equatable, Sendable {
        var title: String
        var description: String
    }

    var id: UUID
    /// The tab whose agent opened it; nil for a person's own shell.
    var opener: UUID?
    var kind: BugReportDraft.Kind
    var area: BugReportDraft.Area
    /// What the report is about, when the opener said so; else the opener's own tab.
    var session: UUID?
    var intake: String?
    var text: Text?
    var state: State = .drafted
    var reference: String?
    var updated: Date

    var draft: BugReportDraft {
        BugReportDraft(id: id, kind: kind, area: area, title: text?.title ?? "", description: text?.description ?? "",
                       session: session, intake: intake)
    }
}

/// The records' file. No `url` keeps them in memory only: a test, or a UI-test reset run.
struct BugReportLedger {
    var url: URL?

    /// As long as the server keeps a report. After it a reference names nothing.
    static let keep: TimeInterval = 90 * 24 * 60 * 60

    func load(now: Date = Date()) -> [BugReportRecord] {
        guard let url, let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([BugReportRecord].self, from: data) else { return [] }
        return records.filter { now.timeIntervalSince($0.updated) < Self.keep }
    }

    func save(_ records: [BugReportRecord]) {
        guard let url, let data = try? JSONEncoder().encode(records) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        // An agent's description of someone's work, so it is theirs alone to read.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
