import AppKit
import SwiftUI

/// The sheet a person approves a report in, and the only thing that sends one. Plain words
/// throughout: the reader may never have seen a log file.
struct BugReportSheet: View {
    @ObservedObject var model: BugReportSheetModel
    @State private var saveError: String?

    static let destination = "The files go to a private store and are deleted after 90 days. Your words and email address are also emailed to Flight Deck's developer."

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
        // Not while it is on its way: whether it arrived would never be known.
        .quittable(model.phase != .sending)
        .onChange(of: model.phase) { saveError = nil }
        .onAppear(perform: model.cameUp)
        .alert("Discard what you wrote?", isPresented: $model.asksToDiscard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive, action: model.discardAndClose)
        } message: {
            Text("The report is not sent, and your text is not kept.")
        }
    }

    // MARK: - Before it is sent

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Self.question(aboutThis: model.record != nil))
                .font(.headline)
                .accessibilityIdentifier("bug-report-question")
            Text("Nothing is sent unless you press Send.").font(.caption).foregroundStyle(.secondary)
        }
        origin
        VStack(alignment: .leading, spacing: 10) {
            field("What went wrong, in one line") {
                if model.isLocked { locked(Self.marked(model.outgoing.title)) } else {
                    // It grows, because an agent's 200 characters would run out of sight in one line, or in four.
                    TextField("", text: $model.draft.title, axis: .vertical)
                        .lineLimit(1...Self.titleLines)
                        // Not `.roundedBorder`: on macOS 15 that one stays a line high, whatever it holds.
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .modifier(Box())
                        .accessibilityLabel("What went wrong, in one line")
                        .accessibilityIdentifier("bug-report-title")
                    if Self.continues(model.draft.title, height: CGFloat(Self.titleLines) * Self.lineHeight) { more("bug-report-title-continues") }
                }
            }
            field("What were you doing, and what happened?") {
                if model.isLocked {
                    ScrollView { locked(Self.marked(model.outgoing.description)) }.frame(height: 110)
                } else {
                    TextEditor(text: $model.draft.description)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .frame(height: 110)
                        .modifier(Box())
                        .accessibilityLabel("What were you doing, and what happened?")
                        .accessibilityIdentifier("bug-report-description")
                }
                // macOS hides scroll bars until something scrolls, so a full box looks like a whole text.
                if Self.continues(model.draft.description) { more("bug-report-continues") }
            }
            field("Your email, if you would like an answer (optional)") {
                if model.isLocked { locked(Text(model.draft.contact ?? "")) } else {
                    TextField("", text: contact)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .modifier(Box())
                        .accessibilityLabel("Your email, optional")
                        .accessibilityIdentifier("bug-report-contact")
                }
            }
            if model.isMasked, !model.isLocked { outgoing }
            if let conversation = model.conversation {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Include this conversation (may contain your code)", isOn: $model.draft.includesTranscript)
                        .accessibilityIdentifier("bug-report-transcript")
                        .disabled(model.isLocked)
                    Text("The one in the tab “\(conversation)”.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.leading, 20)
                }
            }
        }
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

    /// Who wrote the text and what it is about: an agent's words are not the person's until they
    /// have read them.
    @ViewBuilder private var origin: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let writer = model.writer {
                Text("Written by \(writer). Check it before you send it.")
                    .accessibilityIdentifier("bug-report-writer")
            }
            if let about = model.about {
                Text(about).foregroundStyle(.secondary).accessibilityIdentifier("bug-report-about")
            }
            Text(BugReportWords.filed(model.draft.kind, model.draft.area)).foregroundStyle(.secondary)
                .accessibilityIdentifier("bug-report-filed")
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        if let offer = model.offer {
            HStack(alignment: .firstTextBaseline) {
                Text("A draft is waiting, “\(offer.title)”, written by \(offer.writer).")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Review it", action: offer.open)
                    .controlSize(.small)
                    .accessibilityIdentifier("bug-report-offer")
            }
        }
    }

    /// The text while nothing may change. Plain text and not a disabled box: `.disabled` does not
    /// take the keys from a `TextEditor` that already has them.
    private func locked(_ text: Text) -> some View {
        text
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
    }

    /// The words that go, whenever they are not the ones in the boxes.
    private var outgoing: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Private details were replaced. This is the text that is sent:").font(.callout)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Self.marked(model.outgoing.title).fontWeight(.medium)
                    Self.marked(model.outgoing.description)
                }
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(height: 80)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .opacity(model.phase == .collecting ? 0.5 : 1)
            .accessibilityIdentifier("bug-report-outgoing")
            if Self.continues((model.outgoing.title + [.init(text: "\n", isReplaced: false)] + model.outgoing.description).map(\.text).joined(), height: 80 - 16 - 4) {
                more("bug-report-outgoing-continues")
            }
        }
    }

    /// What was replaced stands out by weight and underline as well as color.
    private static func marked(_ pieces: [BugReportWords.Piece]) -> Text {
        pieces.reduce(Text(verbatim: "")) { text, piece in
            text + (piece.isReplaced ? Text(verbatim: piece.text).bold().underline().foregroundColor(.accentColor) : Text(verbatim: piece.text))
        }
    }

    /// What the person types in, drawn alike for a line and for a page.
    private struct Box: ViewModifier {
        func body(content: Content) -> some View {
            content
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        }
    }

    /// More lines than 200 letters of the widest kind take.
    static let titleLines = 10
    static let lineHeight: CGFloat = 16

    private func more(_ identifier: String) -> some View {
        Text("There is more text than fits here. Scroll to read all of it.")
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier(identifier)
    }

    /// Whether a box with room for `height`, the description's unless told otherwise, hides some of `text`.
    static func continues(_ text: String, height: CGFloat = 110 - 8) -> Bool {
        // The sheet's width less its padding, the box's and the text view's own.
        let width: CGFloat = 460 - 32 - 8 - 10
        let size = (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.preferredFont(forTextStyle: .body)]).size
        return size.height > height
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
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    // Counted, so a file below the fold is known of.
                    Text(model.files.isEmpty ? "Files in this report" : "Files in this report: \(model.files.count)").font(.callout)
                    if let warning = model.namesStay {
                        Text(warning)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("bug-report-names-stay")
                    }
                }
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
            .frame(height: 140)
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
        VStack(alignment: .leading, spacing: 4) {
            // Not beside the failure that says the same.
            if let arrival = model.arrival, !model.isLocked, model.phase != .failed(BugReportSheetModel.sentence(BugReportError.uncertain, includesTranscript: false)) {
                Text(arrival).accessibilityIdentifier("bug-report-arrival")
            }
            switch model.phase {
            case .collecting: working(model.progress)
            case .sending: working("Sending…")
            case .failed(let sentence):
                Text(saveError ?? sentence).foregroundStyle(.red)
                    .accessibilityIdentifier("bug-report-failure")
            case .ready, .sent:
                Text(saveError ?? model.problem ?? model.note ?? "").foregroundStyle(.secondary)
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
            if model.phase == .sending {
                Button("Cancel", action: model.cancelSending)
                    .keyboardShortcut(.cancelAction)
                    .help("Stops sending. Nothing more is sent unless you press Send again.")
                    .accessibilityIdentifier("bug-report-cancel-sending")
            } else {
                Button("Don't send", action: model.dontSend)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bug-report-dont-send")
            }
            // Neither has `.defaultAction`, nor the look of one: Return in the title field would
            // send the report, and the two answers are equally good ones.
            if case .failed = model.phase {
                Button("Try again") { finishTyping(); model.tryAgain() }
                    .disabled(!model.canTryAgain)
                    .accessibilityIdentifier("bug-report-try-again")
            } else {
                Button("Send") { finishTyping(); model.send() }
                    .disabled(!model.canSend)
                    .accessibilityIdentifier("bug-report-send")
            }
        }
    }

    /// Letters still being composed (an accent, Japanese) are on screen but not in the draft until
    /// the box gives up the keys. Then they are a change, and the report is made again first.
    private func finishTyping() { NSApp.keyWindow?.makeFirstResponder(nil) }

    private func saveCopy() {
        let copy: Data
        do { copy = try model.copy() } catch { return saveError = "The copy could not be made: \(error.localizedDescription)" }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Flight Deck report.zip"
        panel.begin { answer in
            guard answer == .OK, let url = panel.url else { return }
            do { try copy.write(to: url, options: .atomic); saveError = nil }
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
        let deleted = receipt.expires.map { "Its files are deleted on \($0.formatted(date: .long, time: .omitted))." }
            ?? "Its files are deleted after 90 days."
        return "Use the reference if you write to us about this report. \(deleted)"
    }
}
