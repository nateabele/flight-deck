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
    /// Others that drafted about the same area while this one waited; nil among them is a shell
    /// outside any tab. They were given this report's id, so its answer is theirs as well.
    var joined: [UUID?] = []
    var kind: BugReportDraft.Kind
    var area: BugReportDraft.Area
    /// What the report is about, when the opener said so; else the opener's own tab.
    var session: UUID?
    var intake: String?
    var text: Text?
    var state: State = .drafted
    var reference: String?
    var updated: Date

    func isAsked(by asker: UUID?) -> Bool { opener == asker || joined.contains(asker) }

    var draft: BugReportDraft {
        BugReportDraft(id: id, kind: kind, area: area, title: text?.title ?? "", description: text?.description ?? "",
                       session: session, intake: intake)
    }
}

extension BugReportRecord {
    /// A value from a newer build must not cost the record, because with the record goes a "no".
    /// A state this build does not know reads as that "no": it asks nothing and sends nothing.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func lenient<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? c.decodeIfPresent(type, forKey: key)) ?? nil }
        self.init(id: try c.decode(UUID.self, forKey: .id), opener: lenient(UUID.self, .opener), joined: lenient([UUID?].self, .joined) ?? [],
                  kind: lenient(BugReportDraft.Kind.self, .kind) ?? .bug, area: lenient(BugReportDraft.Area.self, .area) ?? .other,
                  session: lenient(UUID.self, .session), intake: lenient(String.self, .intake), text: lenient(Text.self, .text),
                  state: lenient(State.self, .state) ?? .declined, reference: lenient(String.self, .reference),
                  updated: lenient(Date.self, .updated) ?? Date())
    }
}

/// The records' file. No `url` keeps them in memory only: a test, or a UI-test reset run.
struct BugReportLedger {
    var url: URL?

    /// As long as the server keeps a report. After it a reference names nothing.
    static let keep: TimeInterval = 90 * 24 * 60 * 60

    func load(now: Date = Date()) -> [BugReportRecord] {
        guard let url, let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Readable].self, from: data) else { return [] }
        return records.compactMap(\.record).filter { now.timeIntervalSince($0.updated) < Self.keep }
    }

    /// One at a time, so a record nothing can be made of takes none of the others with it.
    private struct Readable: Decodable {
        var record: BugReportRecord?
        init(from decoder: any Decoder) throws { record = try? BugReportRecord(from: decoder) }
    }

    func save(_ records: [BugReportRecord]) {
        guard let url, let data = try? JSONEncoder().encode(records) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        // An agent's description of someone's work, so it is theirs alone to read.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
