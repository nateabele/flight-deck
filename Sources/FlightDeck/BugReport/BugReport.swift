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
    /// What people and agents wrote that is in it as they wrote it ("the plan"). No rule finds every
    /// name in such text, and the sheet says so.
    var quotes: String?
    var id: String { name }
}

/// A collected report on disk. `directory` is what the person can open and read; `zip` is exactly
/// that directory, so what they saw is what is sent.
struct BugReportBundle: Equatable, Sendable {
    /// The draft's words as they go out, private details already replaced. The server gets these
    /// beside the zip and mails them on, so they get the bundle's redaction and no lesser one.
    var title = ""
    var description = ""
    var directory: URL
    var files: [BugReportFile]
    var zip: URL
    var sha256: String
    /// The file that has to go before the rest fits in one request (`BugReportSize`), however much of
    /// the logs was cut. Such a bundle is made to be looked at, and is never sent.
    var oversized: String?
}

/// What one request may hold, and what that leaves for the archive beside `meta` and the lines between the
/// parts. The archive is cut to fit as it is collected, so nobody presses Send on a report that the server
/// has to refuse.
enum BugReportSize {
    /// The server's limit (`services/bug-report/README.md`).
    static let request = 2_000_000, meta = 64 * 1024, bundle = request - other
    /// What a request should have. The server may spend 10 ms on one, and a larger one takes more; it
    /// goes through only as long as such reports are rare. So the logs are cut to this, and what is never
    /// cut may take it up to `bundle`.
    static let target = 750_000 - other
    private static let other = meta + 1024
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
    /// An error of the server's, or an answer that is not the contract's: the report may be there or not.
    /// The same bundle under the same id is safe to send again.
    case uncertain
    /// The server will never take this id with these files. A report has its id inside its files, so
    /// another id is another bundle, which the person has to see first.
    case idUnusable
}

/// Puts one report together, from its sheet opening to its closing. Each sheet has its own.
@MainActor protocol BugReportCollecting {
    /// The report with these words. The first call gathers what is slow, once; a later one only
    /// writes the words and the zip again, and adds or removes the conversation.
    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle
    /// Whether the person deleted or changed a file of `bundle` in the Finder. A later `collect`
    /// keeps to what they did.
    func wasChanged(_ bundle: BugReportBundle) -> Bool
    func discard(_ bundle: BugReportBundle)
    /// The sheet is gone: stop gathering, and forget what was gathered.
    func finish()
}

/// **Only `BugReportSheetModel` may call this** (`BugReportConsentTests` lists who may name it).
protocol BugReportSending: Sendable {
    func send(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt
}
