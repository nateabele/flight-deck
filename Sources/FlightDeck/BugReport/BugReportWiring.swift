import Foundation

/// **THE PLUG-IN POINT: the one place that chooses the real collector and sender.**
///
/// The sheet, the desk and the CLI know only the protocols in `BugReport.swift`. To connect the
/// real ones, return them from `collector(for:)` and `sender()` here; nothing else changes.
@MainActor
enum BugReportWiring {
    static func collector(for store: SessionStore) -> any BugReportCollecting { BugReportNotConnected() }
    static func sender() -> any BugReportSending { BugReportNotConnected() }
}

/// What stands in until then, and in a test's store: it says so, and gathers and sends nothing.
struct BugReportNotConnected: BugReportCollecting, BugReportSending {
    static let sentence = "This build of Flight Deck cannot send reports yet."
    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle { throw BugReportError.refused(Self.sentence) }
    func discard(_ bundle: BugReportBundle) {}
    func send(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt {
        throw BugReportError.refused(Self.sentence)
    }
}
