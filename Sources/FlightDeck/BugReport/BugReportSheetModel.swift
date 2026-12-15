import FleetKit
import Foundation

/// The report sheet's logic, free of SwiftUI so every state is reached in a test, and **the one
/// type that calls `BugReportSending`**.
///
/// **It always asks before it submits a report** (the maintainer's rule). One press of Send, or of
/// Try again after a failure, is one submission, of the bundle on show at that moment:
/// - Only `send()` and `tryAgain()` reach the sender, and only the sheet's buttons call them. No
///   request, command, agent or phone does, and the desk keeps no reference to a way to.
/// - No consent is remembered. There is no "always send", and "agents may not suggest reports" is
///   only ever a no.
/// - Nothing is sent by a key (Send has no Return), on closing, after a time, on quitting or on a
///   relaunch, and a failure queues nothing: the report goes again when the person presses again.
///
/// A new way to submit breaks this rule, whatever asks for it.
///
/// **What is sent is what was shown.** `send()` takes only `collected`, the bundle whose files the
/// sheet lists, together with the draft it was collected from. Any change to the text or the
/// toggle puts that bundle away and collects again, and Send stays off until the new list is up:
/// the collector may write the text into the bundle, so a secret deleted from the description
/// would otherwise still be sent in a file.
@MainActor
final class BugReportSheetModel: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case collecting
        case ready
        case sending
        case sent(BugReportReceipt)
        /// The sentence to show. With a bundle in hand the sending failed; without, the collecting.
        case failed(String)
    }

    enum Answer: Equatable {
        case sent(reference: String)
        case declined
    }

    @Published var draft: BugReportDraft {
        didSet {
            guard draft != oldValue, !isLocked else { return }
            // At once for the toggle, which is one click; after a pause for text, which is many keys.
            collect(after: draft.includesTranscript != oldValue.includesTranscript ? .zero : settle)
        }
    }
    @Published private(set) var phase: Phase = .collecting
    /// The files on show. While a new list is made the old one stays, dimmed, so the sheet does
    /// not jump under the pointer.
    @Published private(set) var files: [BugReportFile] = []

    /// The agent's draft this answers, nil for one from the Help menu.
    let record: UUID?
    /// The title of the tab it is about; nil when there is no conversation to include.
    let conversation: String?

    private let collector: any BugReportCollecting
    private let sender: any BugReportSending
    private let settle: Duration
    private let onAnswer: (Answer) -> Void
    private let onClose: () -> Void

    private var collected: (draft: BugReportDraft, bundle: BugReportBundle)?
    /// The report's id on the wire. The server refuses an id it has already stored with other
    /// files, and an upload whose answer was lost may have been stored, so a new bundle made
    /// after an attempt gets a new id. "Try Again" keeps both, which the server takes as one report.
    private var uploadID: UUID
    private var attempted = false
    private var isPutAway = false
    private var generation = 0
    private var work: Task<Void, Never>?

    init(draft: BugReportDraft, record: UUID?, conversation: String?,
         collector: any BugReportCollecting, sender: any BugReportSending,
         settle: Duration = .milliseconds(600),
         onAnswer: @escaping (Answer) -> Void = { _ in }, onClose: @escaping () -> Void = {}) {
        self.draft = draft
        self.record = record
        self.conversation = conversation
        self.collector = collector
        self.sender = sender
        self.settle = settle
        self.onAnswer = onAnswer
        self.onClose = onClose
        uploadID = draft.id
        collect(after: .zero)
    }

    // MARK: - What the sheet draws

    /// Nothing may change while the report is on its way, or after.
    var isLocked: Bool {
        switch phase {
        case .sending, .sent: true
        case .collecting, .ready, .failed: false
        }
    }

    /// Why Send is off although the files are ready, or nil.
    var problem: String? {
        // The sheet's boxes are questions, so the shared "The title is empty." would name none of them.
        if asked.title.isEmpty || asked.description.isEmpty { return "Fill in the first two boxes to send this." }
        return BugReportLimits.problem(title: draft.title, description: draft.description, contact: draft.contact)
    }

    var canSend: Bool { phase == .ready && collected != nil && problem == nil }

    /// The files are on disk, and are the ones listed.
    var hasBundle: Bool { collected != nil && phase != .collecting }

    /// Where the files are, for "Show Files".
    var directory: URL? { hasBundle ? collected?.bundle.directory : nil }

    /// The archive, for "Save a Copy…".
    var archive: URL? { hasBundle ? collected?.bundle.zip : nil }

    // MARK: - What its buttons do

    func send() {
        guard canSend, let collected else { return }
        transmit(collected)
    }

    /// After a failed send, the same report again. After a failed collection, another collection.
    func tryAgain() {
        guard case .failed = phase else { return }
        if let collected, problem == nil { transmit(collected) } else { collect(after: .zero) }
    }

    func dontSend() {
        guard !isLocked else { return }
        onAnswer(.declined)
        onClose()
    }

    /// "Done", once it is sent.
    func done() { onClose() }

    func saveCopy(to url: URL) throws {
        guard let archive else { return }
        // Over a file the save panel has already asked about replacing.
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: archive, to: url)
    }

    /// The sheet is gone, whoever closed it: the files go too. Without an answer the draft waits on.
    func putAway() {
        guard !isPutAway else { return }
        isPutAway = true
        work?.cancel()
        // While it is being sent, the sender is still reading the archive.
        if phase != .sending { discardBundle() }
    }

    // MARK: - Collecting and sending

    private func collect(after delay: Duration) {
        guard !isPutAway else { return }
        phase = .collecting
        generation += 1
        let mine = generation
        let previous = work
        previous?.cancel()
        work = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            // One collection at a time: two of one report may share a folder.
            await previous?.value
            guard let self, self.isCurrent(mine) else { return }
            self.discardBundle()
            if self.attempted { self.uploadID = UUID(); self.attempted = false }
            let asked = self.asked
            do {
                let bundle = try await self.collector.collect(asked)
                guard self.isCurrent(mine) else { return self.collector.discard(bundle) }
                self.collected = (asked, bundle)
                self.files = bundle.files
                self.phase = .ready
            } catch {
                guard self.isCurrent(mine) else { return }
                self.files = []
                self.phase = .failed(Self.sentence(error, includesTranscript: asked.includesTranscript))
            }
        }
    }

    private func isCurrent(_ mine: Int) -> Bool { mine == generation && !isPutAway }

    private func discardBundle() {
        guard let bundle = collected?.bundle else { return }
        collected = nil
        collector.discard(bundle)
    }

    /// The draft as it is collected and sent.
    private var asked: BugReportDraft {
        var asked = draft
        asked.id = uploadID
        asked.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        asked.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let contact = draft.contact?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        asked.contact = contact.isEmpty ? nil : contact
        return asked
    }

    private func transmit(_ report: (draft: BugReportDraft, bundle: BugReportBundle)) {
        phase = .sending
        attempted = true
        Task {
            do {
                let receipt = try await sender.send(report.bundle, for: report.draft)
                phase = .sent(receipt)
                onAnswer(.sent(reference: receipt.reference))
                discardBundle()
            } catch {
                phase = .failed(Self.sentence(error, includesTranscript: report.draft.includesTranscript))
                if isPutAway { discardBundle() }
            }
        }
    }

    static func sentence(_ error: any Error, includesTranscript: Bool) -> String {
        switch error as? BugReportError {
        case .nothingToCollect:
            return "Flight Deck found nothing to put in the report."
        case .tooLarge(let bytes):
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            return "The files come to \(size), which is more than a report can hold."
                + (includesTranscript ? " Try it without the conversation." : "")
        case .offline:
            return "Flight Deck could not reach the report server. Check your internet connection."
        case .refused(let sentence):
            return sentence
        case nil:
            return error.localizedDescription
        }
    }
}
