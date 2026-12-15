import Foundation

/// The shared shape of a bug report: what a person is asked to send, what the collector gathered,
/// and what the server answered. The wire contract is `services/bug-report/README.md`.
///
/// **Nothing is sent without a person.** An agent can only open a draft. The sheet shows the files
/// and is the one place that calls `BugReportSending`, because the bundle describes someone's
/// projects and an agent's word is not their consent.
struct BugReportDraft: Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case bug, struggle }
    enum Area: String, Codable, CaseIterable, Sendable { case planning, tasks, tabs, phone, hosts, guided, other }

    var id = UUID()
    var kind: Kind
    var area: Area
    var title: String
    var description: String
    /// The tab the report is about, and the Flight Control intake, when there is one.
    var session: UUID?
    var intake: String?
    /// Off unless the person turns it on: a transcript holds their code and conversation.
    var includesTranscript = false
    var contact: String?
}

/// One file in the bundle, with the plain-language reason the sheet shows beside it.
struct BugReportFile: Equatable, Sendable, Identifiable {
    var name: String
    var bytes: Int
    var why: String
    var id: String { name }
}

/// A collected report on disk. `directory` is what the person can open and read; `zip` is exactly
/// that directory, so what they saw is what is sent.
struct BugReportBundle: Equatable, Sendable {
    var directory: URL
    var files: [BugReportFile]
    var zip: URL
    var sha256: String
}

struct BugReportReceipt: Equatable, Sendable {
    var reference: String
    var expires: Date?
}

enum BugReportError: Error, Equatable {
    case nothingToCollect
    case tooLarge(bytes: Int)
    case offline
    /// The server's own sentence, shown as it is.
    case refused(String)
}

@MainActor protocol BugReportCollecting {
    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle
    func discard(_ bundle: BugReportBundle)
}

protocol BugReportSending: Sendable {
    func send(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt
}
