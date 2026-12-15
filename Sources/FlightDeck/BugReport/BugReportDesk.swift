import FleetKit
import Foundation
import SwiftUI

/// Whether an agent may open a draft at all: Settings → Devices, and the notice's "Don't let
/// agents suggest reports". **It never means a report is sent without asking**: off, there is only
/// nothing to ask about. Read on every request, like `ControlScope.level`. Help → Report a
/// Problem… ignores it.
enum BugReportPreference {
    static let agentDraftsKey = "FlightDeckAgentBugReports"
    static func allowsAgentDrafts(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: agentDraftsKey) as? Bool ?? true
    }
}

/// Every bug report this app knows of: the drafts agents opened, the notice that offers them, and
/// the sheet that is up.
///
/// **An agent's draft only ever adds a line to the sidebar.** It opens no window, selects no tab
/// and takes no focus, because it arrives while the person is typing somewhere. The sheet opens
/// from their click.
///
/// **The limits on asking live here, not in the skill**, because a skill is advice: one report per
/// area and tab, and after a "no" none from that tab again.
@MainActor
final class BugReportDesk: ObservableObject {
    struct Refusal: Error, Equatable {
        var code: String
        var message: String
    }

    @Published private(set) var records: [BugReportRecord] = []
    /// The sheet `RootView` presents. Put away by the sheet's own buttons, or by SwiftUI.
    @Published var sheet: BugReportSheetModel? {
        didSet { if oldValue !== sheet { oldValue?.putAway() } }
    }

    private var ledger = BugReportLedger(url: nil)
    private var collector: any BugReportCollecting = BugReportNotConnected()
    private var sender: any BugReportSending = BugReportNotConnected()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The real file, collector and sender. The app calls this once; a store made by a test keeps
    /// the ones above, which write and send nothing.
    func connect(ledger: BugReportLedger, collector: any BugReportCollecting, sender: any BugReportSending) {
        self.ledger = ledger
        self.collector = collector
        self.sender = sender
        records = ledger.load()
    }

    // MARK: - What an agent asks

    /// `bug-report open`. `opener` is the tab whose token asked, nil for a person's own shell.
    func open(_ asked: WireBugReportDraft, opener: UUID?) -> Result<WireBugReport, Refusal> {
        guard let kind = BugReportDraft.Kind(rawValue: asked.kind) else {
            return .failure(Refusal(code: "bad_report", message: "\"\(asked.kind)\" is not a kind of report. Use bug or struggle."))
        }
        guard let area = BugReportDraft.Area(rawValue: asked.area) else {
            return .failure(Refusal(code: "bad_report", message: "\"\(asked.area)\" is not an area of Flight Deck. Use \(BugReportLimits.areas.joined(separator: ", "))."))
        }
        if let problem = BugReportLimits.problem(title: asked.title, description: asked.description) {
            return .failure(Refusal(code: "bad_report", message: problem))
        }
        guard BugReportPreference.allowsAgentDrafts(defaults) else {
            return .failure(Refusal(code: "reports_off", message: "The person turned off bug reports from agents in Settings. Do not offer one."))
        }
        if let opener, records.contains(where: { $0.opener == opener && $0.state == .declined }) {
            return .failure(Refusal(code: "declined", message: "The person said no to a report from this tab. Do not offer another."))
        }
        let text = BugReportRecord.Text(title: asked.title, description: asked.description)
        // One per area and tab. A person's own shell has no tab, so only a waiting draft collapses there.
        if let at = records.firstIndex(where: {
            $0.opener == opener && $0.area == area && (opener != nil || $0.state == .drafted)
        }) {
            // Newer text knows more, but not than the person, once they have it open to edit.
            if records[at].state == .drafted, sheet?.record != records[at].id {
                records[at].kind = kind
                records[at].text = text
                records[at].session = asked.session ?? opener
                records[at].intake = asked.intake
                records[at].updated = Date()
                ledger.save(records)
            }
            return .success(records[at].wire)
        }
        let record = BugReportRecord(id: UUID(), opener: opener, kind: kind, area: area, session: asked.session ?? opener,
                                     intake: asked.intake, text: text, updated: Date())
        records.append(record)
        ledger.save(records)
        return .success(record.wire)
    }

    /// `bug-report status`. A tab is told of its own drafts; `opener` nil is a person, told of any.
    func status(_ id: UUID, opener: UUID?) -> Result<WireBugReport, Refusal> {
        guard let record = records.first(where: { $0.id == id }), opener == nil || record.opener == opener else {
            return .failure(Refusal(code: "unknown_report", message: "This tab opened no report with that id."))
        }
        return .success(record.wire)
    }

    // MARK: - What the person sees

    /// The draft the notice offers: the oldest one waiting, and none while a sheet is already up.
    var waiting: BugReportRecord? { sheet == nil ? records.first { $0.state == .drafted } : nil }
    var waitingCount: Int { records.filter { $0.state == .drafted }.count }

    /// "Send…" in the notice: opens the sheet, and sends nothing.
    func review(_ record: BugReportRecord, conversation: String?) {
        guard sheet == nil, record.state == .drafted else { return }
        present(record.draft, record: record.id, conversation: conversation)
    }

    /// Help → Report a Problem…: an empty draft, about the tab in front if there is one. No
    /// record: no agent asked, so there is nobody to answer, and closing it is not a "no" to one.
    func reportFromHelp(about session: UUID?, conversation: String?) {
        guard sheet == nil else { return }
        present(BugReportDraft(kind: .bug, area: .other, title: "", description: "", session: session),
                record: nil, conversation: conversation)
    }

    private func present(_ draft: BugReportDraft, record: UUID?, conversation: String?) {
        sheet = BugReportSheetModel(
            draft: draft, record: record, conversation: conversation, collector: collector, sender: sender,
            onAnswer: { [weak self] answer in self?.answered(record, answer) },
            onClose: { [weak self] in self?.sheet = nil })
    }

    /// "Don't send" in the notice.
    func decline(_ id: UUID) { answered(id, .declined) }

    /// Off for every agent, and a "no" to the drafts already waiting.
    func stopAgentDrafts() {
        defaults.set(false, forKey: BugReportPreference.agentDraftsKey)
        for record in records where record.state == .drafted { answered(record.id, .declined) }
    }

    private func answered(_ id: UUID?, _ answer: BugReportSheetModel.Answer) {
        guard let at = records.firstIndex(where: { $0.id == id }) else { return }
        switch answer {
        case .sent(let reference): records[at].state = .sent; records[at].reference = reference
        case .declined: records[at].state = .declined
        }
        records[at].text = nil
        records[at].updated = Date()
        ledger.save(records)
    }
}

extension BugReportRecord {
    var wire: WireBugReport { WireBugReport(id: id, state: state.rawValue, reference: reference) }
}
