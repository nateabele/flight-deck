import SwiftUI

/// A send-back waiting on its note (spec §7.5): the tasks it sends, by node id, and the note it
/// opens with — empty from the review bar, the drift's reason from a drifted task's inspector.
struct SendBackRequest: Identifiable, Equatable {
    let id = UUID()
    var chosen: [String]
    var note: String = ""
}

/// Send Back's sheet: the chosen tasks, a required note, and Cancel / Send Back (⌘↩). A refusal
/// (`IntakeService.sendBack`) shows under the note, and the sheet stays open.
struct SendBackSheet: View {
    /// The chosen tasks' titles, in plan order.
    let titles: [String]
    /// Sends the note; nil once sent, else why not.
    let onSend: (String) -> String?
    let onCancel: () -> Void

    @State private var note: String
    @State private var refusal: String?
    @FocusState private var focused: Bool

    init(titles: [String], note: String = "", refusal: String? = nil,
         onSend: @escaping (String) -> String?, onCancel: @escaping () -> Void) {
        self.titles = titles
        self.onSend = onSend
        self.onCancel = onCancel
        _note = State(initialValue: note)
        _refusal = State(initialValue: refusal)
    }

    private var canSend: Bool { !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Send Back to Planning").font(.headline)
                Text("One Revise round reworks these tasks from your note. Your edits and drops stay as they are.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            section(titles.count == 1 ? "Task" : "\(titles.count) Tasks") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { _, title in
                        Label(title, systemImage: "arrow.uturn.backward")
                            .font(.callout)
                            .lineLimit(2)
                    }
                }
                .accessibilityIdentifier("send-back-tasks")
            }
            section("Note") {
                TextEditor(text: $note)
                    .font(.callout)
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 96, maxHeight: 220)
                    .overlay(alignment: .topLeading) {
                        if note.isEmpty && !focused {
                            Text("What should change, and why").font(.callout).foregroundStyle(.tertiary)
                                .padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    .accessibilityIdentifier("send-back-note")
            }
            if let refusal {
                Text(refusal)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("send-back-refusal")
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Send Back") { refusal = onSend(note) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
                    .help(canSend ? "Run one Revise round on these tasks, then come back to review" : "Write a note first")
                    .accessibilityIdentifier("send-back-send")
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { focused = true }
        // A refusal is about the note it was given; a new word makes it stale.
        .onChange(of: note) { refusal = nil }
        .accessibilityIdentifier("send-back-sheet")
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}
