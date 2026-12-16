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
/// **What is sent is what was shown.** `submit()` takes only `collected`, the bundle whose files the
/// sheet lists, together with the draft it was collected from, and only while that draft is what
/// the sheet's boxes say and the folder still holds those files. Anything else collects again and
/// waits for another press. Any change to the text or the toggle does the same, and Send stays off
/// until the new list is up: the text is written into the bundle, so a secret deleted from the
/// description would otherwise still be sent in a file.
///
/// **A press is for what has been read.** Anything that changes what the sheet shows (the files, the
/// text, the bundle, a failure) starts a second in which Send and Try again do nothing. A second
/// Space, or the other half of a double click, was aimed at what stood there before: it sent a list
/// that had been up for 60 ms. The wait is in `send()` and `tryAgain()` themselves, since a button that
/// has the keyboard still acts when it is disabled.
///
/// **A send ends with its sheet, with Cancel, or after `BugReportSender.limit`**, and none of the
/// three is ever picked up again by itself.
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

    /// An agent's draft that waits while the person writes their own.
    struct Offer {
        var title: String
        var writer: String
        var open: () -> Void
    }

    enum Answer: Equatable {
        case sent(reference: String)
        case declined
    }

    @Published var draft: BugReportDraft {
        didSet {
            if draft != oldValue { startReading() }
            // While it is locked the boxes are plain text. Should a change get in all the same,
            // `submit` sees that the bundle is not of this draft.
            guard draft != oldValue, !isLocked else { return }
            note = nil
            // At once for the toggle, which is one click; after a pause for text, which is many keys.
            collect(after: draft.includesTranscript != oldValue.includesTranscript ? .zero : settle)
        }
    }
    @Published private(set) var phase: Phase = .collecting {
        didSet {
            guard phase != oldValue else { return }
            startReading()
            if oldValue == .sending { leftSending = .now }
        }
    }
    /// What is shown has been up long enough to be what a press is about.
    @Published private(set) var isRead = false
    /// The files on show. While a new list is made the old one stays, dimmed, so the sheet does
    /// not jump under the pointer.
    @Published private(set) var files: [BugReportFile] = []
    /// The words as they go out, beside the files they came with.
    @Published private(set) var outgoing: (title: [BugReportWords.Piece], description: [BugReportWords.Piece]) = ([], [])

    /// Why the sheet is waiting for another press, when it is not a failure.
    @Published private(set) var note: String?
    /// Stays until a report is sent: whatever is changed after it, the first may be there already.
    @Published private(set) var arrival: String?
    /// "Don't send" was pressed (or Escape) over text the person wrote.
    @Published var asksToDiscard = false

    /// The agent's draft this answers, nil for one from the Help menu.
    let record: UUID?
    /// The title of the tab it is about; nil when there is no conversation to include.
    let conversation: String?
    /// Who wrote the text, nil when it is the person.
    let writer: String?
    let about: String?
    private let offered: Offer?

    private let collector: any BugReportCollecting
    private let sender: any BugReportSending
    private let settle: Duration
    private let reading: Duration
    private var readingTask: Task<Void, Never>?
    private var leftSending: ContinuousClock.Instant?
    private let onAnswer: (Answer) -> Void
    private let onClose: () -> Void

    /// The draft's id is this bundle's own. The server refuses an id it has already stored with
    /// other files, and an upload whose answer was lost may have been stored. Trying again keeps
    /// both, which the server takes as one report.
    private var collected: (draft: BugReportDraft, bundle: BugReportBundle)? { didSet { startReading() } }
    /// As it was opened, to tell whether the person has written anything.
    private let original: BugReportDraft
    private var isPutAway = false
    private var hasGathered = false
    private var sending: Task<Void, Never>?
    private var generation = 0
    private var work: Task<Void, Never>?

    init(draft: BugReportDraft, record: UUID?, conversation: String?, writer: String? = nil, about: String? = nil, offer: Offer? = nil,
         collector: any BugReportCollecting, sender: any BugReportSending,
         settle: Duration = .milliseconds(600), reading: Duration = .seconds(1),
         onAnswer: @escaping (Answer) -> Void = { _ in }, onClose: @escaping () -> Void = {}) {
        self.draft = draft
        self.record = record
        self.conversation = conversation
        self.writer = writer
        self.about = about
        offered = offer
        original = draft
        self.collector = collector
        self.sender = sender
        self.settle = settle
        self.reading = reading
        self.onAnswer = onAnswer
        self.onClose = onClose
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
        if let problem = BugReportLimits.problem(title: draft.title, description: draft.description, contact: draft.contact) { return problem }
        // A replacement can be longer than what it replaced, and the server counts what it gets.
        return collected.flatMap { BugReportLimits.problem(title: $0.bundle.title, description: $0.bundle.description) }
    }

    var canSend: Bool { phase == .ready && isRead && isCurrent && problem == nil }

    var canTryAgain: Bool { if case .failed = phase { isRead } else { false } }

    /// The sheet is on the window. Until then nobody read anything: the report may have been gathered
    /// behind another sheet, and the click that closed that one must not find Send already on.
    func cameUp() { startReading() }

    private func startReading() {
        if isRead { isRead = false }
        readingTask?.cancel()
        readingTask = Task { [weak self, reading] in
            try? await Task.sleep(for: reading)
            if !Task.isCancelled { self?.isRead = true }
        }
    }

    /// The bundle was made from exactly what the boxes say now.
    private var isCurrent: Bool {
        guard var made = collected?.draft else { return false }
        made.id = draft.id
        return made == asked
    }

    /// The person changed the text they were given, or wrote some.
    var isEdited: Bool {
        (draft.title, draft.description, draft.contact ?? "") != (original.title, original.description, original.contact ?? "")
    }

    /// Gone once the person writes: opening the other draft would put their text away.
    var offer: Offer? { isEdited || isLocked ? nil : offered }

    /// What to look through before sending, nil when no file holds anyone's own words.
    var namesStay: String? { files.isEmpty ? nil : BugReportWords.namesStay(files.compactMap(\.quotes)) }

    /// Something in the boxes goes out as something else, so what goes is shown beneath them.
    var isMasked: Bool { (outgoing.title + outgoing.description).contains(where: \.isReplaced) }

    var progress: String {
        hasGathered ? "Updating the files…" : "Gathering the files. This can take up to 20 seconds, and you can write meanwhile."
    }

    /// The files are on disk, and are the ones listed.
    var hasBundle: Bool { collected != nil && phase != .collecting }

    /// Where the files are, for "Show Files".
    var directory: URL? { hasBundle ? collected?.bundle.directory : nil }

    /// The archive, for "Save a Copy…".
    var archive: URL? { hasBundle ? collected?.bundle.zip : nil }

    // MARK: - What its buttons do

    func send() {
        guard canSend else { return }
        submit()
    }

    /// After a failed send, the same report again. After a failed collection, another collection.
    func tryAgain() {
        guard canTryAgain else { return }
        submit()
    }

    /// Stops the upload. What has reached the server by then stays there.
    func cancelSending() {
        guard phase == .sending else { return }
        sending?.cancel()
    }

    func dontSend() {
        // Escape is this and, while sending, Cancel: pressed twice it must not be a lasting "no" to a
        // report that may have arrived.
        guard !isLocked, leftSending.map({ $0.duration(to: .now) >= reading }) ?? true else { return }
        if isEdited { asksToDiscard = true } else { discardAndClose() }
    }

    func discardAndClose() {
        guard !isLocked else { return }
        onAnswer(.declined)
        onClose()
    }

    /// "Done", once it is sent.
    func done() { onClose() }

    /// The archive itself, read when the person asks for a copy: while they choose a place for it
    /// the report may be sent, and its files deleted.
    func copy() throws -> Data {
        guard let archive else { throw CocoaError(.fileNoSuchFile) }
        return try Data(contentsOf: archive)
    }

    func saveCopy(to url: URL) throws { try copy().write(to: url, options: .atomic) }

    /// The sheet is gone, whoever closed it: the files go too. Without an answer the draft waits on.
    func putAway() {
        guard !isPutAway else { return }
        isPutAway = true
        work?.cancel()
        // Nobody can see or stop an upload without its sheet.
        sending?.cancel()
        // While it is being sent, the sender is still reading the archive.
        if phase != .sending { putFilesAway() }
    }

    private func putFilesAway() {
        discardBundle()
        collector.finish()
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
            var asked = self.asked
            asked.id = UUID()
            do {
                let bundle = try await self.collector.collect(asked)
                guard self.isCurrent(mine) else { return self.collector.discard(bundle) }
                self.collected = (asked, bundle)
                self.hasGathered = true
                self.files = bundle.files
                self.outgoing = (BugReportWords.pieces(written: asked.title, sent: bundle.title),
                                 BugReportWords.pieces(written: asked.description, sent: bundle.description))
                self.phase = bundle.oversized.map { .failed(Self.tooBig($0)) } ?? .ready
            } catch {
                guard self.isCurrent(mine) else { return }
                self.files = []
                self.outgoing = ([], [])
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

    /// What the boxes say, as it is collected and sent.
    private var asked: BugReportDraft {
        var asked = draft
        asked.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        asked.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let contact = draft.contact?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        asked.contact = contact.isEmpty ? nil : contact
        return asked
    }

    /// The one way to the sender, for one press.
    private func submit() {
        guard problem == nil, let report = collected else { return collect(after: .zero) }
        guard isCurrent else {
            note = "The text has changed since these files were made. Look at the new list, then press Send."
            return collect(after: .zero)
        }
        guard !collector.wasChanged(report.bundle) else {
            note = "You changed the files, so this list is new. Look at it, then press Send."
            return collect(after: .zero)
        }
        // "Try again" with the file still there. It is listed so that it can be found, and not to be sent.
        guard report.bundle.oversized == nil else { return collect(after: .zero) }
        phase = .sending
        note = nil
        sending = Task {
            do {
                let receipt = try await sender.send(report.bundle, for: report.draft)
                arrival = nil
                phase = .sent(receipt)
                onAnswer(.sent(reference: receipt.reference))
                putFilesAway()
                return
            } catch where Self.isCancellation(error) {
                phase = .ready
                arrival = "Sending was stopped. The report may already have arrived. Sent again unchanged, it still counts as one report."
                if !isCurrent, !isPutAway { collect(after: .zero) }
            } catch {
                phase = .failed(Self.sentence(error, includesTranscript: report.draft.includesTranscript))
                // Kept for after an edit, which makes another report of it.
                if error as? BugReportError == .uncertain { arrival = "The report may already have arrived. Sent again unchanged, it still counts as one report." }
                // Its files can never be sent under its id, so Try again makes others to look at.
                if error as? BugReportError == .idUnusable { discardBundle() }
            }
            if isPutAway { putFilesAway() }
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool { error is CancellationError || (error as? URLError)?.code == .cancelled }

    static func tooBig(_ file: String) -> String {
        "This report is too big to send, even with its logs cut short. Press Show files, move \(file) to the Trash, then press Try again."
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
        case .uncertain:
            return "The report server did not confirm the report. It may have arrived all the same, and trying again cannot send it twice."
        case .idUnusable:
            return "The report server could not take this report. Try again makes a new one for you to look at and send."
        case nil:
            return error.localizedDescription
        }
    }
}
