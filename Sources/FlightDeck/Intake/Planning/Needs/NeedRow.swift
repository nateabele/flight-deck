import IntakeKit
import SwiftUI

/// What a row's buttons do, from the intake detail view (`IntakeService+Needs`). Each runs on the
/// maintainer's click and never on a timer; a probe runs only inside `markMet` and `check`.
struct NeedActions {
    typealias Result = IntakeService.NeedActionResult
    var open: (String) -> Void
    /// The optional note says how it was met; it reaches the tasks the need blocks.
    var markMet: (NeedItem, String?) async -> Result
    var check: (NeedItem) async -> ProbeOutcome?
    var notNeeded: (NeedItem, String) async -> Result
    var merge: (NeedItem, NeedItem) async -> Result
    var addNote: (NeedItem, String) async -> Result

    /// Does nothing; for renders.
    static let inert = NeedActions(open: { _ in }, markMet: { _, _ in .met }, check: { _ in nil },
                                   notNeeded: { _, _ in .met }, merge: { _, _ in .met }, addNote: { _, _ in .met })
}

/// How a need reads in words, kept apart from the views so the copy is one place.
enum NeedText {
    static func kindSymbol(_ kind: NeedKind) -> String {
        switch kind {
        case .credential: "key"
        case .infra: "server.rack"
        case .access: "person.badge.key"
        case .approval: "checkmark.seal"
        case .outbound: "paperplane"
        case .signoff: "signature"
        }
    }

    static func kindName(_ kind: NeedKind) -> String {
        switch kind {
        case .credential: "Credential"
        case .infra: "Infrastructure"
        case .access: "Access"
        case .approval: "Approval"
        case .outbound: "Outbound message"
        case .signoff: "Sign-off"
        }
    }

    static func source(_ source: NeedSource) -> String {
        switch source {
        case .declared: "Declared"
        case .inferred: "Inferred"
        case .blocked: "From a block"
        }
    }

    /// The full text of a probe: a command as written (it is what runs), an env check as the
    /// variable's name (the value is never read back).
    static func probe(_ probe: NeedProbe) -> String {
        switch probe {
        case .env(let name): "$\(name) is set and non-empty"
        case .command(let command, _): command
        }
    }

    /// "Passed 2 minutes ago" or "Failed 2 minutes ago on work, personal".
    static func result(_ outcome: ProbeOutcome, now: Date = Date()) -> String {
        let ago = RelativeDateTimeFormatter().localizedString(for: min(outcome.at, now), relativeTo: now)
        guard !outcome.passed else { return "Passed \(ago)" }
        let accounts = outcome.failingAccounts
        return accounts.isEmpty ? "Failed \(ago)" : "Failed \(ago) on \(accounts.joined(separator: ", "))"
    }
}

/// One unmet need: what it is, why it is on the plan, what waits on it, what its probe says, and
/// the ways to settle it.
struct NeedRow: View {
    let item: NeedItem
    let outcome: ProbeOutcome?
    /// The other unmet needs this one can be merged into.
    let mergeTargets: [NeedItem]
    /// False before review: only the read-only probe check is offered.
    var resolvable = true
    /// False where a task cannot be opened (the project's Needs popover): its pills are labels.
    var opensTasks = true
    let taskTitle: (String) -> String
    let actions: NeedActions

    @State private var running = false
    @State private var message: String?
    @State private var sheet: NoteSheet.Kind?
    /// A probe need's optional Mark met note; a need with no probe asks for it in a sheet.
    @State private var metNote = ""

    /// Whether Mark met runs a probe (one click) or is the person's word (a note sheet).
    private var probed: Bool { !item.need.probesToRun.isEmpty }

    private var probes: [(label: String?, probe: NeedProbe)] {
        if let probe = item.need.probe { return [(nil, probe)] }
        return (item.need.anyOf ?? []).compactMap { alt in alt.probe.map { (alt.label, $0) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: NeedText.kindSymbol(item.need.kind))
                    .foregroundStyle(.secondary)
                    .help(NeedText.kindName(item.need.kind))
                Text(item.title).font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            Text(NeedText.source(item.need.source))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(.quaternary, in: Capsule())
            blocks
            if let evidence = item.need.evidence, !evidence.isEmpty {
                Text("\u{201C}\(evidence)\u{201D}")
                    .font(.callout.italic())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            ForEach(Array(probes.enumerated()), id: \.offset) { _, entry in probeText(entry.label, entry.probe) }
            if let outcome { resultView(outcome) }
            if let message { Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if resolvable, probed {
                TextField("Note for Mark met (optional)", text: $metNote)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .accessibilityIdentifier("need-met-note")
            }
            buttons
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $sheet) { kind in
            NoteSheet(kind: kind, title: item.title) { text in
                switch kind {
                case .notNeeded: await perform { await actions.notNeeded(item, text) }
                case .note: await perform { await actions.addNote(item, text) }
                case .met: await perform { await actions.markMet(item, text.isEmpty ? nil : text) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("need-row")
    }

    @ViewBuilder
    private var blocks: some View {
        if item.blocks.isEmpty {
            Text("Blocks nothing").font(.callout).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("Blocks:").font(.callout).foregroundStyle(.secondary)
                PillFlow(spacing: 6, lineSpacing: 6) {
                    ForEach(item.blocks, id: \.self) { id in
                        if opensTasks {
                            Button { actions.open(id) } label: { pill(id) }
                                .buttonStyle(.plain)
                                .help("Open \(taskTitle(id))")
                        } else {
                            pill(id).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func pill(_ id: String) -> some View {
        Text(taskTitle(id))
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: 220)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
    }

    private func probeText(_ label: String?, _ probe: NeedProbe) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let label { Text(label).font(.caption).foregroundStyle(.secondary) }
            Text(NeedText.probe(probe))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func resultView(_ outcome: ProbeOutcome) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(NeedText.result(outcome), systemImage: outcome.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.callout)
                .foregroundStyle(outcome.passed ? Color.green : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            if outcome.results.contains(where: { !$0.output.isEmpty }) {
                DisclosureGroup("Probe output") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(outcome.results, id: \.account) { result in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.account).font(.caption.weight(.semibold))
                                Text(result.output.isEmpty ? "(no output)" : result.output)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .font(.caption)
            }
        }
    }

    private var buttons: some View {
        PillFlow(spacing: 8, lineSpacing: 6) {
            if resolvable, probed {
                Button("Mark met") {
                    Task {
                        let note = metNote.trimmingCharacters(in: .whitespacesAndNewlines)
                        if await perform({ await actions.markMet(item, note.isEmpty ? nil : note) }) == .met { metNote = "" }
                    }
                }
            }
            if resolvable, !probed { Button("Mark met…") { sheet = .met } }
            if probed {
                Button("Check again") {
                    Task {
                        running = true
                        defer { running = false }
                        message = nil
                        _ = await actions.check(item)
                    }
                }
            }
            if resolvable { Button("Not needed…") { sheet = .notNeeded } }
            if resolvable, !mergeTargets.isEmpty {
                Menu("Merge into…") {
                    ForEach(mergeTargets) { target in
                        Button(target.title) { Task { await perform { await actions.merge(item, target) } } }
                    }
                }
                .menuIndicator(.hidden)
                .fixedSize()
            }
            if resolvable { Button("Add note…") { sheet = .note } }
            if running { ProgressView().controlSize(.small).accessibilityLabel("Running the probe") }
        }
        .controlSize(.small)
        .disabled(running)
    }

    /// Runs an action with the row's buttons off, and shows what went wrong. A probe that failed
    /// shows through the last result above, so it adds no message of its own.
    @discardableResult
    private func perform(_ action: () async -> NeedActions.Result) async -> NeedActions.Result {
        running = true
        defer { running = false }
        message = nil
        let result = await action()
        if case .failed(let text) = result { message = text }
        return result
    }
}

/// A met need, compact: what closed it and why.
struct NeedMetRow: View {
    let item: NeedItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.callout).fixedSize(horizontal: false, vertical: true)
                if let reason = item.closeReason, !reason.isEmpty {
                    Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The small sheet behind Not needed… (a reason is required), Add note… and a probe-less
/// need's Mark met… (the note is optional).
struct NoteSheet: View {
    enum Kind: String, Identifiable {
        case notNeeded, note, met
        var id: String { rawValue }
    }

    let kind: Kind
    let title: String
    let submit: (String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var prompt: String {
        switch kind {
        case .notNeeded: "Why isn't this needed?"
        case .note: "Note"
        case .met: "How was it met? (optional)"
        }
    }
    private var confirm: String {
        switch kind {
        case .notNeeded: "Not Needed"
        case .note: "Add Note"
        case .met: "Mark Met"
        }
    }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).lineLimit(2)
            TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(confirm) {
                    let reason = trimmed
                    dismiss()
                    Task { await submit(reason) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(kind != .met && trimmed.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}
