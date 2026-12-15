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
/// **The limits on asking live here, not in the skill**, because a skill is advice: one waiting
/// draft per area whoever wrote it, three in all, one a day from a tab for an area it already
/// reported, and after a "no" none from that tab again. A caller with no tab (a person's shell, or
/// an agent whose server gives it no tab's token) is one asker, whose "no" lasts a day.
@MainActor
final class BugReportDesk: ObservableObject {
    struct Refusal: Error, Equatable {
        var code: String
        var message: String
    }

    /// What tabs and planning requests are called, for the sentences that say what a draft is about.
    struct Names {
        var tab: (UUID) -> String? = { _ in nil }
        var intake: (UUID) -> String? = { _ in nil }
    }

    static let mostWaiting = 3
    static let day: TimeInterval = 24 * 60 * 60
    /// A click this soon after the notice changed was aimed at what stood there before.
    static let settling: TimeInterval = 1

    @Published private(set) var records: [BugReportRecord] = [] { didSet { noteOffer() } }
    /// The sheet `RootView` presents. Put away by the sheet's own buttons, or by SwiftUI.
    @Published var sheet: BugReportSheetModel? {
        didSet { if oldValue !== sheet { oldValue?.putAway(); noteOffer() } }
    }

    private var ledger = BugReportLedger(url: nil)
    private var collector: @MainActor () -> any BugReportCollecting = { BugReportNotConnected() }
    private var sender: any BugReportSending = BugReportNotConnected()
    private var names = Names()
    private let defaults: UserDefaults
    private let now: () -> Date
    private var offer: (id: UUID?, since: Date) = (nil, .distantPast)

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) { self.defaults = defaults; self.now = now }

    /// The real file, collector and sender. The app calls this once; a store made by a test keeps
    /// the ones above, which write and send nothing. `collector` is evaluated for each sheet: what
    /// one gathers is kept for its report and no other.
    func connect(ledger: BugReportLedger, collector: @autoclosure @escaping @MainActor () -> any BugReportCollecting,
                 sender: any BugReportSending, names: Names = Names()) {
        self.ledger = ledger
        self.collector = collector
        self.sender = sender
        self.names = names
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
        // Here and not only in the CLI: anything that speaks the socket's protocol can ask.
        let text = BugReportRecord.Text(title: BugReportWords.line(asked.title), description: BugReportWords.visible(asked.description))
        if let problem = BugReportLimits.problem(title: text.title, description: text.description) {
            return .failure(Refusal(code: "bad_report", message: problem))
        }
        let intake = asked.intake.flatMap(UUID.init(uuidString:))
        guard asked.intake == nil || intake != nil else {
            return .failure(Refusal(code: "bad_report", message: "The intake must be its full id."))
        }
        guard BugReportPreference.allowsAgentDrafts(defaults) else {
            return .failure(Refusal(code: "reports_off", message: "The person turned off bug reports from agents in Settings. Do not offer one."))
        }
        let now = now()
        func isToday(_ record: BugReportRecord) -> Bool { now.timeIntervalSince(record.updated) < Self.day }
        if records.contains(where: { $0.state == .declined && $0.isAsked(by: opener) && (opener != nil || isToday($0)) }) {
            return .failure(Refusal(code: "declined", message: opener == nil
                ? "The person said no to a report today. Do not offer another."
                : "The person said no to a report from this tab. Do not offer another."))
        }
        // One waiting draft per area, whoever asks: two tabs that hit one fault are one question.
        if let at = records.firstIndex(where: { $0.area == area && $0.state == .drafted }) {
            if records[at].opener != opener {
                // The first one's words stay, since the notice names who wrote them.
                if !records[at].joined.contains(opener) { records[at].joined.append(opener) }
            } else if sheet?.record != records[at].id {
                // Newer text knows more, but not than the person, once they have it open to edit.
                records[at].kind = kind
                records[at].text = text
                records[at].session = asked.session ?? opener
                records[at].intake = intake?.uuidString
                records[at].updated = now
            }
            ledger.save(records)
            return .success(records[at].wire)
        }
        if let sent = records.last(where: { $0.area == area && $0.state == .sent && $0.isAsked(by: opener) && isToday($0) }) {
            return .failure(Refusal(code: "already_reported", message: "A report about that area was already sent today\(sent.reference.map { " (\($0))" } ?? ""). Do not offer another."))
        }
        guard waitingCount < Self.mostWaiting else {
            return .failure(Refusal(code: "too_many_waiting", message: "\(Self.mostWaiting) reports already wait for the person's answer. Do not offer another."))
        }
        let record = BugReportRecord(id: UUID(), opener: opener, kind: kind, area: area, session: asked.session ?? opener,
                                     intake: intake?.uuidString, text: text, updated: now)
        records.append(record)
        ledger.save(records)
        return .success(record.wire)
    }

    /// `bug-report status`. A tab is told of its own drafts; `opener` nil is a person, told of any.
    func status(_ id: UUID, opener: UUID?) -> Result<WireBugReport, Refusal> {
        guard let record = records.first(where: { $0.id == id }), opener == nil || record.isAsked(by: opener) else {
            return .failure(Refusal(code: "unknown_report", message: "This tab opened no report with that id."))
        }
        return .success(record.wire)
    }

    // MARK: - What the person sees

    /// The draft the notice offers: the oldest one waiting, and none while a sheet is already up.
    var waiting: BugReportRecord? { sheet == nil ? records.first { $0.state == .drafted } : nil }
    var waitingCount: Int { records.filter { $0.state == .drafted }.count }

    func writer(of record: BugReportRecord) -> String { BugReportWords.writer(opener: record.opener, tab: record.opener.flatMap(names.tab)) }

    private func noteOffer() {
        let id = waiting?.id
        if id != offer.id { offer = (id, now()) }
    }

    /// A click in the notice. It counts only for the draft that was there long enough to be read:
    /// the next one takes the place of the last, buttons and all, the moment that is answered.
    func fromNotice(_ record: BugReportRecord, _ act: () -> Void) {
        guard offer.id == record.id, now().timeIntervalSince(offer.since) >= Self.settling else { return }
        act()
    }

    /// "Review…" in the notice: opens the sheet, and sends nothing.
    func review(_ record: BugReportRecord, conversation: String?) {
        guard sheet == nil, record.state == .drafted else { return }
        present(record.draft, record: record, conversation: conversation)
    }

    func review(_ record: BugReportRecord) { review(record, conversation: record.session.flatMap(names.tab)) }

    /// Help → Report a Problem…: an empty draft, about the tab in front if there is one. No
    /// record: no agent asked, so there is nobody to answer, and closing it is not a "no" to one.
    /// A draft that waits is offered in the sheet, since what the person came to say may be in it.
    func reportFromHelp(about session: UUID?, conversation: String?) {
        guard sheet == nil else { return }
        // Turned off in Settings, what an agent wrote before is not brought up here either.
        let waiting = BugReportPreference.allowsAgentDrafts(defaults) ? waiting : nil
        present(BugReportDraft(kind: .bug, area: .other, title: "", description: "", session: session), record: nil, conversation: conversation,
                offer: waiting.map { record in
                    .init(title: record.text?.title ?? "", writer: writer(of: record)) { [weak self] in
                        self?.sheet = nil
                        self?.review(record)
                    }
                })
    }

    private func present(_ draft: BugReportDraft, record: BugReportRecord?, conversation: String?, offer: BugReportSheetModel.Offer? = nil) {
        let id = record?.id
        sheet = BugReportSheetModel(
            draft: draft, record: id, conversation: conversation, writer: record.map(writer),
            about: BugReportWords.about(draft, tab: draft.session.flatMap(names.tab), intake: draft.intake.flatMap(UUID.init(uuidString:)).flatMap(names.intake)),
            offer: offer, collector: collector(), sender: sender,
            onAnswer: { [weak self] answer in self?.answered(id, answer) },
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
        var next = records
        func close(_ at: Int, _ state: BugReportRecord.State, _ reference: String? = nil) {
            next[at].state = state; next[at].reference = reference; next[at].text = nil; next[at].updated = now()
        }
        switch answer {
        case .sent(let reference): close(at, .sent, reference)
        case .declined:
            // A "no" is to those who asked, so it answers everything each of them has waiting.
            let asked = [next[at].opener] + next[at].joined
            for other in next.indices where other == at || (asked.contains(next[other].opener) && next[other].state == .drafted) { close(other, .declined) }
        }
        records = next
        ledger.save(records)
    }
}

extension BugReportRecord {
    var wire: WireBugReport { WireBugReport(id: id, state: state.rawValue, reference: reference) }
}
