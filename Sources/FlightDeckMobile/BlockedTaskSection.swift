import FleetKit
import SwiftUI

/// A released task's Blocked section (the Mac's `BlockedSection`): what the swarm agent said blocks
/// it, the fields it asked for (a radio-style picker, toggles, text), a note, and Send, which the
/// Mac turns into the reply it types into the agent's tab. The answers live on the review model
/// (`BlockerDraft`), so the 1.5 s refresh that keeps the task live never wipes them; they clear
/// once sent. Without `canReply` (an older Mac) the block shows and the form does not.
struct BlockedTaskSection: View {
    let task: String
    let blocker: WireTaskBlocker
    let review: IntakeReviewModel
    let commands: IntakeCommandModel
    let canReply: Bool
    /// Reads the detail and the review again after the ack: the block clears on the Mac.
    let refresh: () -> Void

    private var fields: [WireBlockerField] { blocker.fields ?? [] }
    private var draft: BlockerDraft { review.blockerDraft(task, for: blocker) }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.byline(blocker, now: Date())).font(.caption).foregroundStyle(.secondary)
                Text(blocker.summary).font(.subheadline).textSelection(.enabled)
            }
            if canReply {
                ForEach(fields) { field($0) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.noteTitle(fields)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    TextEditor(text: binding(get: { $0.note }, set: { $0.note = $1 }))
                        .frame(minHeight: fields.isEmpty ? 88 : 60)
                        .font(.subheadline)
                }
                if let message = commands.message {
                    Text(message).font(.subheadline).foregroundStyle(.red)
                }
                let answers = draft.wire(fields)
                let sending = commands.inFlight.contains(.blockerReply(task: task, blockerKey: blocker.key, answers: answers, note: draft.note))
                Button {
                    commands.blockerReply(task: task, blocker: blocker, answers: answers, note: draft.note) {
                        review.clearBlockerDraft(task)
                        refresh()
                    }
                } label: {
                    Text(sending ? "Sending…" : "Send to \(blocker.agentName)").font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!draft.canSend(fields) || sending)
            } else {
                Text("Answer it on your Mac for now.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Blocked").foregroundStyle(.red)
        }
        .onAppear { commands.clearMessage() }
    }

    /// "PinkPelican · 2 days ago", or just the name when the time is unknown — the Mac's byline.
    static func byline(_ blocker: WireTaskBlocker, now: Date) -> String {
        guard let since = blocker.since else { return blocker.agentName }
        let ago = RelativeDateTimeFormatter().localizedString(for: min(since, now), relativeTo: now)
        return "\(blocker.agentName) · \(ago)"
    }

    /// "Reply" when the agent asked in words only, "Anything else" under its questions.
    static func noteTitle(_ fields: [WireBlockerField]) -> String { fields.isEmpty ? "Reply" : "Anything else" }

    // MARK: - Fields

    @ViewBuilder private func field(_ field: WireBlockerField) -> some View {
        switch field.kind {
        case "choice":
            // No option picked to start: a picker showing a default would read as an answer.
            Picker(field.label, selection: binding(get: { $0.choice(field) }, set: { $0.choose($1, in: field) })) {
                Text("Choose…").tag(String?.none)
                ForEach(field.options, id: \.self) { Text($0).tag(Optional($0)) }
            }
            .pickerStyle(.inline)
            .font(.subheadline)
        case "multi":
            VStack(alignment: .leading, spacing: 6) {
                Text(field.label).font(.subheadline.weight(.medium))
                ForEach(field.options, id: \.self) { option in
                    Toggle(option, isOn: binding(get: { $0.picked(option, in: field) }, set: { $0.pick(option, $1, in: field) }))
                        .font(.subheadline)
                }
            }
        case "check":
            Toggle(field.label, isOn: binding(get: { $0.checked(field) }, set: { $0.check($1, field) })).font(.subheadline)
        case "longText":
            VStack(alignment: .leading, spacing: 4) {
                Text(field.label).font(.subheadline.weight(.medium))
                TextEditor(text: binding(get: { $0.text(field) }, set: { $0.setText($1, field) }))
                    .frame(minHeight: 60)
                    .font(.subheadline)
            }
        default:
            // "text", and a kind newer than this build: a labelled value.
            VStack(alignment: .leading, spacing: 4) {
                Text(field.label).font(.subheadline.weight(.medium))
                TextField(field.label, text: binding(get: { $0.text(field) }, set: { $0.setText($1, field) }))
                    .font(.subheadline)
            }
        }
    }

    /// A binding into this task's draft on the review model.
    private func binding<T>(get: @escaping (BlockerDraft) -> T, set: @escaping (inout BlockerDraft, T) -> Void) -> Binding<T> {
        Binding(get: { get(review.blockerDraft(task, for: blocker)) },
                set: { value in
                    var next = review.blockerDraft(task, for: blocker)
                    set(&next, value)
                    review.setBlockerDraft(next, for: task)
                })
    }
}
