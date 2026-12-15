import IntakeKit
import SwiftUI

/// What the inspector needs to show a blocked swarm task and answer it.
struct BlockedTaskContext {
    /// The task's block; nil for a task whose agent is not waiting on anyone.
    var blocker: (TaskSet.Node) -> TaskBlocker?
    /// Types the reply into the agent's tab; returns why it could not.
    var send: (_ text: String, _ session: UUID) -> String?
    var open: (UUID) -> Void
}

/// The task inspector's Blocked section: what the swarm agent said blocks it, the fields it asked
/// for (radio buttons, checkboxes, labelled text), a free-text note, and Send, which types the
/// answers into the agent's tab as a prompt (`BlockerReply`). Shown only while the task is blocked.
struct BlockedSection: View {
    let blocker: TaskBlocker
    let send: (_ text: String, _ session: UUID) -> String?
    let open: (UUID) -> Void

    @State private var answers: [String: BlockerAnswer] = [:]
    @State private var note = ""
    @State private var error: String?

    private var fields: [BlockerField] { blocker.form?.fields ?? [] }
    private var canSend: Bool { BlockerReply.hasContent(form: blocker.form, answers: answers, note: note) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(Self.tint)
                Text("BLOCKED").font(.caption.weight(.bold)).foregroundStyle(Self.tint)
                Text(Self.byline(blocker, now: Date())).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 6)
                Button("Open Tab") { open(blocker.session) }
                    .controlSize(.small)
                    .help("Show \(blocker.agentName)'s tab")
                    .accessibilityIdentifier("task-blocked-open")
            }
            Text(blocker.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("task-blocked-summary")
            ForEach(fields) { field in fieldView(field) }
            VStack(alignment: .leading, spacing: 4) {
                Text(fields.isEmpty ? "Reply" : "Anything else").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .frame(height: fields.isEmpty ? 84 : 56)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.15)))
                    .accessibilityLabel(fields.isEmpty ? "Reply" : "Anything else")
                    .accessibilityIdentifier("task-blocked-note")
            }
            HStack(spacing: 8) {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("task-blocked-error")
                }
                Spacer(minLength: 0)
                Button("Send to \(blocker.agentName)") { submit() }
                    .buttonStyle(.borderedProminent)
                    .screenShortcut("Send to \(blocker.agentName)", KeyboardShortcut(.return, modifiers: .command))
                    .disabled(!canSend)
                    .help("Type these answers into the agent's tab (⌘↩)")
                    .accessibilityIdentifier("task-blocked-send")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Self.tint.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Self.tint.opacity(0.35)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("task-blocked")
    }

    static let tint = Color.red

    /// "PinkPelican · 2 days ago", or just the name when the time is unknown.
    static func byline(_ blocker: TaskBlocker, now: Date) -> String {
        guard let since = blocker.since else { return blocker.agentName }
        let ago = RelativeDateTimeFormatter().localizedString(for: min(since, now), relativeTo: now)
        return "\(blocker.agentName) · \(ago)"
    }

    @ViewBuilder
    private func fieldView(_ field: BlockerField) -> some View {
        switch field.kind {
        case .choice:
            VStack(alignment: .leading, spacing: 4) {
                label(field)
                Picker(field.label, selection: choice(field)) {
                    ForEach(field.options, id: \.self) { Text($0).tag(Optional($0)) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .accessibilityIdentifier("task-blocked-field-\(field.id)")
            }
        case .multi:
            VStack(alignment: .leading, spacing: 4) {
                label(field)
                ForEach(field.options, id: \.self) { option in
                    Toggle(option, isOn: picked(option, in: field)).toggleStyle(.checkbox)
                        .accessibilityIdentifier("task-blocked-field-\(field.id)-\(option)")
                }
            }
        case .check:
            Toggle(isOn: checked(field)) { Text(field.label).font(.callout).fixedSize(horizontal: false, vertical: true) }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("task-blocked-field-\(field.id)")
        case .text:
            VStack(alignment: .leading, spacing: 4) {
                label(field)
                TextField(field.label, text: text(field)).textFieldStyle(.roundedBorder).labelsHidden()
                    .accessibilityIdentifier("task-blocked-field-\(field.id)")
            }
        case .longText:
            VStack(alignment: .leading, spacing: 4) {
                label(field)
                TextEditor(text: text(field))
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .frame(height: 56)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.15)))
                    .accessibilityLabel(field.label)
                    .accessibilityIdentifier("task-blocked-field-\(field.id)")
            }
        }
    }

    private func label(_ field: BlockerField) -> some View {
        Text(field.label).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Bindings

    /// No option picked to start: a radio group showing a default would read as an answer.
    private func choice(_ field: BlockerField) -> Binding<String?> {
        Binding(get: { if case .choice(let s)? = answers[field.id] { s } else { nil } },
                set: { answers[field.id] = $0.map(BlockerAnswer.choice) })
    }

    private func picked(_ option: String, in field: BlockerField) -> Binding<Bool> {
        Binding(get: { if case .multi(let set)? = answers[field.id] { set.contains(option) } else { false } },
                set: { on in
                    var set: Set<String> = if case .multi(let s)? = answers[field.id] { s } else { [] }
                    if on { set.insert(option) } else { set.remove(option) }
                    answers[field.id] = .multi(set)
                })
    }

    private func checked(_ field: BlockerField) -> Binding<Bool> {
        Binding(get: { if case .check(let on)? = answers[field.id] { on } else { false } },
                set: { answers[field.id] = .check($0) })
    }

    private func text(_ field: BlockerField) -> Binding<String> {
        Binding(get: { if case .text(let s)? = answers[field.id] { s } else { "" } },
                set: { answers[field.id] = .text($0) })
    }

    private func submit() {
        guard canSend else { return }
        let reply = BlockerReply.text(summary: blocker.summary, form: blocker.form, answers: answers, note: note)
        error = send(reply, blocker.session)
    }
}
