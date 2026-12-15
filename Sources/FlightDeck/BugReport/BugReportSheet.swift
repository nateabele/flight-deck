import AppKit
import SwiftUI

/// The sheet a person approves a report in, and the only thing that sends one. Plain words
/// throughout: the reader may never have seen a log file.
struct BugReportSheet: View {
    @ObservedObject var model: BugReportSheetModel
    @State private var saveError: String?

    static let destination = "Your report goes to a private store at flightdeckapp.dev. Only Flight Deck's developer can read it, and it is deleted after 90 days."

    /// "This" is what an agent saw go wrong; a report from the Help menu starts with nothing.
    static func question(aboutThis: Bool) -> String {
        aboutThis ? "Send a report about this to Flight Deck's developer?" : "Send a report to Flight Deck's developer?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .sent(let receipt) = model.phase {
                sent(receipt)
            } else {
                form
            }
        }
        .padding(16)
        .frame(width: 460, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bug-report-sheet")
        .onChange(of: model.phase) { saveError = nil }
    }

    // MARK: - Before it is sent

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Self.question(aboutThis: model.record != nil))
                .font(.headline)
                .accessibilityIdentifier("bug-report-question")
            Text("Nothing is sent unless you press Send.").font(.caption).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 10) {
            field("What went wrong, in one line") {
                TextField("", text: $model.draft.title)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("What went wrong, in one line")
                    .accessibilityIdentifier("bug-report-title")
            }
            field("What were you doing, and what happened?") {
                TextEditor(text: $model.draft.description)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(height: 110)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    .accessibilityLabel("What were you doing, and what happened?")
                    .accessibilityIdentifier("bug-report-description")
            }
            field("Your email, if you would like an answer (optional)") {
                TextField("", text: contact)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Your email, optional")
                    .accessibilityIdentifier("bug-report-contact")
            }
            if let conversation = model.conversation {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Include this conversation (may contain your code)", isOn: $model.draft.includesTranscript)
                        .accessibilityIdentifier("bug-report-transcript")
                    Text("The one in the tab “\(conversation)”.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.leading, 20)
                }
            }
        }
        .disabled(model.isLocked)
        Divider()
        files
        Text(Self.destination)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("bug-report-destination")
        status
        buttons
    }

    private func field(_ label: String, @ViewBuilder _ control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).accessibilityHidden(true)
            control()
        }
    }

    private var contact: Binding<String> {
        Binding(get: { model.draft.contact ?? "" }, set: { model.draft.contact = $0.isEmpty ? nil : $0 })
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                // Counted, so a file below the fold is known of.
                Text(model.files.isEmpty ? "Files in this report" : "Files in this report: \(model.files.count)").font(.callout)
                Spacer()
                Button("Show files") {
                    guard let directory = model.directory else { return }
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory.path)
                }
                .controlSize(.small)
                .disabled(model.directory == nil)
                .accessibilityIdentifier("bug-report-show-files")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.files) { row($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(height: 165)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .opacity(model.phase == .collecting ? 0.5 : 1)
            .accessibilityIdentifier("bug-report-files")
        }
    }

    private func row(_ file: BugReportFile) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline) {
                Text(file.name).font(.callout).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(file.why)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("bug-report-file")
    }

    /// One line with room kept for it, so a change of state does not resize the sheet.
    private var status: some View {
        Group {
            switch model.phase {
            case .collecting: working("Getting the files ready…")
            case .sending: working("Sending…")
            case .failed(let sentence):
                Text(saveError ?? sentence).foregroundStyle(.red)
                    .accessibilityIdentifier("bug-report-failure")
            case .ready, .sent:
                Text(model.problem ?? "").foregroundStyle(.secondary)
                    .accessibilityIdentifier("bug-report-problem")
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("bug-report-progress")
    }

    private var buttons: some View {
        HStack {
            if case .failed = model.phase, model.archive != nil {
                Button("Save a copy", action: saveCopy)
                    .accessibilityIdentifier("bug-report-save")
            }
            Spacer()
            Button("Don't send", action: model.dontSend)
                .keyboardShortcut(.cancelAction)
                .disabled(model.isLocked)
                .accessibilityIdentifier("bug-report-dont-send")
            // Neither has `.defaultAction`, nor the look of one: Return in the title field would
            // send the report, and the two answers are equally good ones.
            if case .failed = model.phase {
                Button("Try again", action: model.tryAgain)
                    .accessibilityIdentifier("bug-report-try-again")
            } else {
                Button("Send", action: model.send)
                    .disabled(!model.canSend)
                    .accessibilityIdentifier("bug-report-send")
            }
        }
    }

    private func saveCopy() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Flight Deck report.zip"
        panel.begin { answer in
            guard answer == .OK, let url = panel.url else { return }
            do { try model.saveCopy(to: url); saveError = nil }
            catch { saveError = "The copy could not be saved: \(error.localizedDescription)" }
        }
    }

    // MARK: - After

    @ViewBuilder private func sent(_ receipt: BugReportReceipt) -> some View {
        Label("Your report was sent. Thank you.", systemImage: "checkmark.circle.fill")
            .font(.headline)
            .accessibilityIdentifier("bug-report-sent")
        HStack(spacing: 8) {
            Text("Reference").foregroundStyle(.secondary)
            Text(receipt.reference)
                .font(.body.monospaced().weight(.medium))
                .textSelection(.enabled)
                .accessibilityIdentifier("bug-report-reference")
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(receipt.reference, forType: .string)
            }
            .controlSize(.small)
            .accessibilityLabel("Copy the reference")
            .accessibilityIdentifier("bug-report-copy")
        }
        Text(Self.afterword(receipt))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Done", action: model.done)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("bug-report-done")
        }
    }

    static func afterword(_ receipt: BugReportReceipt) -> String {
        let deleted = receipt.expires.map { "It is deleted on \($0.formatted(date: .long, time: .omitted))." }
            ?? "It is deleted after 90 days."
        return "Use the reference if you write to us about this report. \(deleted)"
    }
}
