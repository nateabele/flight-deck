import Foundation

/// The one place that chooses the real collector and sender. The sheet, the desk and the CLI know
/// only the protocols in `BugReport.swift`.
@MainActor
enum BugReportWiring {
    static func collector(for store: SessionStore) -> any BugReportCollecting { BugReportCollector.live(store: store) }
    static func sender() -> any BugReportSending { BugReportSender() }
}

/// What a test's store has: it says so, and gathers and sends nothing.
struct BugReportNotConnected: BugReportCollecting, BugReportSending {
    static let sentence = "This build of Flight Deck cannot send reports yet."
    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle { throw BugReportError.refused(Self.sentence) }
    func wasChanged(_ bundle: BugReportBundle) -> Bool { false }
    func discard(_ bundle: BugReportBundle) {}
    func finish() {}
    func send(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt {
        throw BugReportError.refused(Self.sentence)
    }
}
