import SwiftUI

/// The line above the sidebar's New Session button that offers an agent's draft. Part of the
/// sidebar rather than an alert or a floating panel: it covers nothing, takes no focus, and waits.
struct BugReportNotice: View {
    let kind: BugReportDraft.Kind
    let title: String
    /// Who wrote it, since the app has checked none of it.
    let writer: String
    /// How many drafts wait, this one among them.
    let count: Int
    let onReview: () -> Void
    let onDecline: () -> Void
    let onNever: () -> Void

    /// Not "Don't ask again", which can be read as "send without asking".
    static let never = "Don't let agents suggest reports"

    /// Not "Send…": it opens the report and sends nothing.
    static let review = "Review…"

    static func lead(_ kind: BugReportDraft.Kind) -> String {
        switch kind {
        case .bug: "Draft report: something went wrong"
        case .struggle: "Draft report: trouble using Flight Deck"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "ladybug").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(Self.lead(kind))
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                // Up here, not beside the buttons: in the narrowest sidebar either cut both their titles short.
                Spacer(minLength: 0)
                if count > 1 { Text("1 of \(count)").font(.caption).foregroundStyle(.secondary).fixedSize() }
                Menu {
                    Button(Self.never, action: onNever)
                        .accessibilityIdentifier("bug-report-notice-never")
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("More")
                .accessibilityIdentifier("bug-report-notice-more")
            }
            Text("“\(title)”")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("bug-report-notice-title")
            Text("Written by \(writer)")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("bug-report-notice-writer")
            Text(BugReportSheet.question(aboutThis: true))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("bug-report-notice-question")
            HStack(spacing: 8) {
                Button(Self.review, action: onReview)
                    .help("Opens the report so you can read it first. Nothing is sent yet.")
                    .fixedSize()
                    .accessibilityLabel("Review the report")
                    .accessibilityIdentifier("bug-report-notice-review")
                Button("Don't send", action: onDecline)
                    .fixedSize()
                    .accessibilityIdentifier("bug-report-notice-decline")
            }
            .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bug-report-notice")
    }
}

/// Puts the notice above `content` when there is a draft to offer. Observes the desk itself, so the
/// sidebar's own body does not run again for it.
struct BugReportNoticeSlot: ViewModifier {
    @ObservedObject var desk: BugReportDesk
    /// Read here as well as in the desk, so turning it off in Settings takes the notice away at once.
    @AppStorage(BugReportPreference.agentDraftsKey) private var isOn = true

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if isOn, let record = desk.waiting {
                BugReportNotice(kind: record.kind, title: record.text?.title ?? "", writer: desk.writer(of: record), count: desk.waitingCount,
                                onReview: { desk.fromNotice(record) { desk.review(record) } },
                                onDecline: { desk.fromNotice(record) { desk.decline(record.id) } },
                                onNever: { desk.stopAgentDrafts() })
                    .padding([.horizontal, .top], 8)
            }
            content
        }
    }
}

/// Presents the desk's sheet over the window.
struct BugReportPresenter: ViewModifier {
    let sheets: RootSheets
    @ObservedObject var desk: BugReportDesk
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content.sheet(.report, in: sheets, item: $desk.sheet, onDismiss: onDismiss) { BugReportSheet(model: $0) }
    }
}

/// Help ▸ Report a Problem…. Reads no state, as every `Commands` here must (`FlightDeckCommands`),
/// and is never disabled: it works with no tab open and no agent running, which is when a person
/// may need it most.
struct BugReportCommands: Commands {
    let store: SessionStore

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Report a Problem…") {
                // The sheet belongs to the main window, and Settings may be in front of it.
                SessionWindow.main?.makeKeyAndOrderFront(nil)
                store.reportProblemFromHelp()
            }
        }
    }
}

extension SessionStore {
    func reportProblemFromHelp() {
        bugReports.reportFromHelp(about: selectedSessionID, conversation: selectedSessionID.flatMap { title(of: $0) })
    }
}
