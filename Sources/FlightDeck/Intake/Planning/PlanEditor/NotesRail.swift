import AppKit
import Combine
import IntakeKit
import OSLog
import SwiftUI

/// The plan version a note was written on, when that is not the one on screen: its checkpoint
/// and the name the rail gives it ("Draft · Round 0").
struct NotePin: Equatable {
    let checkpoint: Int
    let label: String
}

/// One card on the notes rail (spec §7.3). `anchorY` is where its quote's line sits, in the
/// rail's own coordinates; nil for a note with no place beside the text — unanchored, detached,
/// or with the editor not on screen to measure.
struct NoteCardModel: Equatable, Identifiable {
    let id: UUID
    let kind: NoteKind
    let quote: String?
    let note: String
    var anchorY: CGFloat?
    /// Its quote can't be found in the plan any more: shown at the top, never dropped.
    let detached: Bool
    /// An earlier round already read it: dimmed and read-only (`.removeNote` only withdraws a
    /// pending note — the prompt it shaped can't be taken back).
    let consumed: Bool
    /// Written on another version of the plan than the one shown: listed under that version
    /// (never as lost), with its quote, and openable there.
    var pin: NotePin?
    /// An Ask thread rides the rail as a card of its own, placed like a note (`id` is the thread's).
    var ask: AskCardModel?
    /// The title of the thread that left this note, for its "✦ from thread" line.
    var fromThread: String?
}

/// The rail decided without a view: which cards, in what order, where each sits, and the words
/// for the summary chip and the next-round tooltip. Pure, so `NotesRailModelTests` pins it.
enum NotesRailModel {
    /// The notes written on the version shown come first: pending, then the ones earlier rounds
    /// consumed. Within each: notes with no place in the text — detached (their quote is gone
    /// from the very version it was selected in), then unanchored (about the whole plan) — at the
    /// top, then anchored notes in document order. A detached note keeps its quote: that is how
    /// the human recognises what it was about.
    ///
    /// Notes written on another version (`pinned` says which) follow, grouped by version, the
    /// latest first. They have no place in this text and are not looked for in it: each keeps its
    /// quote, its version and its tape order, and never reads as lost.
    static func cards(notes: [TapeNote], plan: String, pinned: (TapeNote) -> NotePin? = { _ in nil },
                      lineY: (Range<String.Index>) -> CGFloat?) -> [NoteCardModel] {
        cards(notes: notes, located: { entry in entry.note.anchor?.locate(in: plan).map { NSRange($0, in: plan) } },
              pinned: pinned, lineY: { range in Range(range, in: plan).flatMap(lineY) })
    }

    /// The same, with each note's quote already found (`located`, nil when it can't be) — the
    /// rail's own form: it redraws on every scroll beat, and finding every quote in a long plan
    /// on each one was most of the cost of a scroll.
    static func cards(notes: [TapeNote], located: (TapeNote) -> NSRange?, pinned: (TapeNote) -> NotePin? = { _ in nil },
                      lineY: (NSRange) -> CGFloat?) -> [NoteCardModel] {
        func group(_ notes: [TapeNote], consumed: Bool) -> [NoteCardModel] {
            var detached: [NoteCardModel] = [], unanchored: [NoteCardModel] = []
            var anchored: [(at: Int, card: NoteCardModel)] = []
            for entry in notes {
                let note = entry.note
                guard let anchor = note.anchor else {
                    unanchored.append(NoteCardModel(id: note.id, kind: note.kind, quote: nil, note: note.note,
                                                    anchorY: nil, detached: false, consumed: consumed))
                    continue
                }
                guard let range = located(entry) else {
                    detached.append(NoteCardModel(id: note.id, kind: note.kind, quote: anchor.quote, note: note.note,
                                                  anchorY: nil, detached: true, consumed: consumed))
                    continue
                }
                anchored.append((range.location,
                                 NoteCardModel(id: note.id, kind: note.kind, quote: anchor.quote, note: note.note,
                                               anchorY: lineY(range), detached: false, consumed: consumed)))
            }
            // Stable: two notes on the same quote keep the order they were made in.
            let ordered = anchored.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
            return detached + unanchored + ordered.map(\.element.card)
        }
        let pins = notes.map { ($0, pinned($0)) }
        let here = pins.filter { $0.1 == nil }.map(\.0)
        let elsewhere: [NoteCardModel] = pins.compactMap { entry, pin in
            guard let pin, let anchor = entry.note.anchor else { return nil }
            return NoteCardModel(id: entry.id, kind: entry.note.kind, quote: anchor.quote, note: entry.note.note, anchorY: nil,
                                 detached: false, consumed: entry.consumedBy != nil, pin: pin)
        }
        // Stable sort by version, latest first: notes of one version keep their tape order.
        let grouped = elsewhere.enumerated().sorted { a, b in
            let (x, y) = (a.element.pin?.checkpoint ?? 0, b.element.pin?.checkpoint ?? 0)
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
        return group(here.filter { $0.consumedBy == nil }, consumed: false)
            + group(here.filter { $0.consumedBy != nil }, consumed: true)
            + grouped
    }

    /// Whether the other-versions section is open: the human's choice once made; before that,
    /// closed while this version has notes of its own (it must not crowd them) and open when it has none.
    static func otherVersionsExpanded(choice: Bool?, hasOwnNotes: Bool) -> Bool { choice ?? !hasOwnNotes }

    /// The collapsed section's row: "1 note on another version", "3 notes on other versions".
    static func otherVersionsTitle(_ pinned: [NoteCardModel]) -> String {
        let versions = Set(pinned.compactMap { $0.pin?.checkpoint }).count
        return "\(pinned.count) note\(pinned.count == 1 ? "" : "s") on \(versions == 1 ? "another version" : "other versions")"
    }

    /// "4 notes for the next round" for the chip (nil with no pending notes), and "Sends your 3
    /// edits and 4 notes" for the play keys' tooltip (nil when the next round gets nothing of
    /// the human's). Counts, never estimates.
    static func summary(pending: Int, edits: Int) -> (chip: String?, tooltip: String?) {
        let notes = "\(pending) note\(pending == 1 ? "" : "s")"
        let changes = "\(edits) edit\(edits == 1 ? "" : "s")"
        let chip = pending > 0 ? "\(notes) for the next round" : nil
        let parts = (edits > 0 ? [changes] : []) + (pending > 0 ? [notes] : [])
        return (chip, parts.isEmpty ? nil : "Sends your " + parts.joined(separator: " and "))
    }

    /// Where each placeable card's top goes: on its anchor's line, or pushed down just far
    /// enough to clear the card above it (in anchor order) by `minGap`. Cards without an
    /// `anchorY` aren't placed — the rail stacks those at its top. A card with no measured
    /// height counts as zero tall, so two cards never share a Y even before measurement.
    static func layout(_ cards: [NoteCardModel], heights: [UUID: CGFloat] = [:], minGap: CGFloat) -> [UUID: CGFloat] {
        let placeable = cards.enumerated().compactMap { i, card in card.anchorY.map { (i, $0, card.id) } }
            .sorted { ($0.1, $0.0) < ($1.1, $1.0) }
        var out: [UUID: CGFloat] = [:]
        var floor = -CGFloat.infinity
        for (_, y, id) in placeable {
            let top = max(y, floor)
            out[id] = top
            floor = top + (heights[id] ?? 0) + minGap
        }
        return out
    }

    /// Whether a draft says enough to send: some text — except Delete, whose kind is the whole
    /// request. Replace without its replacement would ask the round to guess.
    static func draftCommits(kind: NoteKind, text: String) -> Bool {
        kind == .delete || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// The words and symbols each kind wears — shared by the selection toolbar, the cards and the
/// band's hover. Kinds are told apart by these alone, never by colour (HIG ruling, W4): every
/// note's band is the one system highlight, so a plan with five kinds of note doesn't read as
/// five competing colour codes, and Delete isn't the red of an error or of a deletion ghost.
enum NoteStyle {
    /// What a human can start. Question is gone from the toolbar: ✦ Ask replaces it, with an
    /// answer. A Question note already on a tape still shows (`label`, `symbol` and `placeholder`
    /// keep their arm), and its card's tag still reads "Question".
    static let kinds: [NoteKind] = [.comment, .mustChange, .replace, .delete]

    static func label(_ kind: NoteKind) -> String {
        switch kind {
        case .comment: "Comment"
        case .question: "Question"
        case .mustChange: "Must change"
        case .replace: "Replace"
        case .delete: "Delete"
        }
    }

    static func symbol(_ kind: NoteKind) -> String {
        switch kind {
        case .comment: "text.bubble"
        case .question: "questionmark.bubble"
        case .mustChange: "exclamationmark.bubble"
        case .replace: "arrow.left.arrow.right"
        case .delete: "delete.left"
        }
    }

    static func placeholder(_ kind: NoteKind) -> String {
        switch kind {
        case .comment: "Add a comment"
        case .question: "Ask the next round"
        case .mustChange: "What must change?"
        case .replace: "Replace it with…"
        case .delete: "Why cut it? (optional)"
        }
    }

    /// Every note's highlight: the system's find-highlight yellow, at a subtle strength under
    /// the text (dimmer once a round has read the note).
    static let highlight = NSColor.findHighlightColor
    static let highlightAlpha: CGFloat = 0.3
    static let consumedAlpha: CGFloat = 0.16

    /// The "4 notes for the next round" chip: neutral, like any other count in the header —
    /// yellow read as a warning, and as one more kind colour.
    static let chipForeground = NSColor.secondaryLabelColor
    static let chipFill = NSColor.labelColor.withAlphaComponent(0.07)

    /// What the band says under the pointer: the kind, then the note.
    static func hover(kind: NoteKind, note: String) -> String {
        note.isEmpty ? (kind == .comment ? "Highlight" : label(kind)) : "\(label(kind)): \(note)"
    }
}

extension View {
    /// The notes chip's neutral capsule (`NoteStyle.chipFill`), matching the plan header's
    /// other chips in size.
    func notesChipStyle() -> some View {
        background(Color(nsColor: NoteStyle.chipFill), in: Capsule())
            .foregroundStyle(Color(nsColor: NoteStyle.chipForeground))
    }
}

/// What the editor tints: every visible note with an anchor, and the draft being written.
struct NoteMark: Equatable {
    let id: UUID
    let kind: NoteKind
    let anchor: NoteAnchor
    let consumed: Bool
    let draft: Bool
}

/// A note being written in the rail: created by a toolbar kind (or ✎ with no selection) and sent
/// only when committed.
struct NoteDraft: Equatable {
    let id = UUID()
    var kind: NoteKind
    let anchor: NoteAnchor?
    var text = ""
}

/// Scroll, resize and edit beats — its own object so only the rail's aligned lane redraws on
/// every scroll event, not the inspector or the detail pane around it.
///
/// At most one beat a frame: a trackpad scroll posts a bounds change for every clip view it
/// moves, several per frame, and each beat re-lays the whole rail.
@MainActor
final class NotesGeometry: ObservableObject {
    @Published private(set) var beat = 0
    static let frame: TimeInterval = 1.0 / 60
    private var scheduled = false
    private var last = Date.distantPast

    func bump() {
        guard !scheduled else { return }
        scheduled = true
        let wait = max(0, Self.frame - Date().timeIntervalSince(last))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduled = false
                self.last = Date()
                self.beat &+= 1
            }
        }
    }
}

/// The state the editor, the selection toolbar and the rail share for one intake. The detail
/// pane holds it in `@State` (not `@StateObject`) so its own body doesn't re-render on a draft
/// keystroke; the views that draw notes observe it.
///
/// Sent notes and removals are shown at once, before the runner folds them into the tape:
/// with no live runner a `.note` sits unread in `commands.jsonl` until the next tick starts one,
/// and a rail that waited for the tape would swallow the human's note for seconds.
@MainActor
final class PlanNotesController: ObservableObject {
    let geometry = NotesGeometry()

    @Published var draft: NoteDraft? { didSet { if draft?.kind != oldValue?.kind || draft?.id != oldValue?.id { marksChanged() } } }
    /// The human's edit hunks on the plan head — the "3 edits" of the next-round tooltip.
    @Published private(set) var edits = 0
    @Published var tapeNotes: [TapeNote] = [] { didSet { if tapeNotes != oldValue { prune() } } }
    @Published private var sent: [PlanNote] = []
    @Published private var removed: Set<UUID> = []
    /// Types the human changed that the tape does not show yet: a `.setNoteKind` is only a
    /// queued command until a runner folds it, and the rail would flip back meanwhile.
    @Published private var retyped: [UUID: NoteKind] = [:]

    /// Queues a command for this intake's runner; bound by the detail pane.
    var send: (TapeCommand) -> Void = { _ in }
    /// This intake's ask threads — what the Ask cards and the thread panel read, and the API they
    /// send through (`IntakeService+Threads`); bound by the detail pane. nil before binding.
    var threads: IntakeThreadBinding? { didSet { bindThreads() } }
    /// The thread panel's model and the Ask cards' source; built when the detail pane binds
    /// `threads`, and kept (with its session memory) while it stays on one intake.
    private(set) var threadPanel: ThreadPanelModel?
    private var threadWatch: AnyCancellable?
    /// The editor redraws the proposed edits' bars when the threads change.
    var onThreadsChanged: (() -> Void)?
    /// The panel moved to another thread: a half-made Edit on the last one is let go.
    var onThreadSwitched: (() -> Void)?
    private var switchWatch: AnyCancellable?
    private var threadRanges: [ThreadID: NSRange?] = [:]
    /// Opens the inspector in Notes mode so a draft started from the toolbar has somewhere to be
    /// written. An explicit switch, and the only one the rail makes: focus in the plan used to
    /// hand the rail the inspector too, which took the Rounds editor away whenever the human
    /// clicked into the plan just to read it.
    var showRail: () -> Void = {}
    /// What a dropped file's path is made relative to — the intake's project directory.
    var projectPath: String?
    /// The checkpoint whose plan the editor shows — what a new anchor is selected in.
    var checkpoint: Int? { didSet { if checkpoint != oldValue { marksChanged() } } }
    /// The checkpoint a note was written on (`NoteVersion.resolve`), and the name the rail gives
    /// a checkpoint; bound by the detail pane, which holds the tape and its plan files.
    var versionOf: (TapeNote) -> Int? = { $0.note.anchor?.checkpoint }
    var versionLabel: (Int) -> String? = { _ in nil }
    /// Takes the plan view to a checkpoint's plan (the same navigation as the round list's).
    var openCheckpoint: (Int) -> Void = { _ in }
    /// Where "Show in that version" is taking the editor: the version and the anchor to find in
    /// its text. Held until the editor has that text, then used once (`PlanNotesBridge.takeReveal`).
    struct Reveal: Equatable {
        let checkpoint: Int
        let anchor: NoteAnchor
        var asked = Date()
    }
    var pendingReveal: Reveal?
    /// The editor's answer to a reveal when the version is already on screen.
    var revealPending: () -> Void = {}
    /// Switches the plan section to its plan view (it may be showing a diff); bound by it.
    var showPlan: () -> Void = {}
    private var reportedLost: Set<UUID> = []
    /// The intake these notes belong to, and whether the human opened or closed the rail's
    /// other-versions section for it (nil: the rail decides — closed while a note of this
    /// version sits beside its line, open when there is none). Kept for the session, per
    /// intake, past `reset()` and past the detail view being made again.
    var intakeID: UUID?
    private static var versionSectionChoices: [UUID: Bool] = [:]
    var otherVersionsExpanded: Bool? {
        get { intakeID.flatMap { Self.versionSectionChoices[$0] } }
        set {
            guard let intakeID else { return }
            Self.versionSectionChoices[intakeID] = newValue
            objectWillChange.send()
        }
    }
    static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "notes")
    /// The editor's text as it stands, typed-but-uncommitted edits included: anchors are
    /// located in what the human sees.
    private(set) var plan = ""
    /// The editor's selection, for ✎ Annotate: with text selected it comments on it.
    var selection: NSRange?
    /// The top edge of a range's first line in window coordinates (y up); set by the editor.
    var lineTop: ((NSRange) -> CGFloat?)?
    /// The editor re-tints when the marks change.
    var onMarksChanged: (() -> Void)?
    /// Where each mark's quote is in `plan` (absent: can't be found) — found by the editor,
    /// which keeps them across keystrokes, so the rail never searches the plan itself.
    private(set) var located: [UUID: NSRange] = [:]
    /// The editor's undo stack: adding and removing a note are undoable where the human is
    /// working (⌘Z in the plan), each undo sending the command that reverses it.
    weak var undoManager: UndoManager?

    /// Every note to show: the tape's, minus the ones withdrawn, plus the ones sent that the
    /// tape doesn't hold yet.
    var notes: [TapeNote] {
        let onTape = Set(tapeNotes.map(\.id))
        return (tapeNotes.filter { !removed.contains($0.id) }
            + sent.filter { !onTape.contains($0.id) && !removed.contains($0.id) }.map { TapeNote(note: $0, consumedBy: nil) })
            .map { entry in
                guard entry.consumedBy == nil, let kind = retyped[entry.id] else { return entry }
                var entry = entry
                entry.note.kind = kind
                return entry
            }
    }

    var pendingCount: Int { notes.filter { $0.consumedBy == nil }.count }

    /// The version `entry` was written on when that is not the one on screen — the rail lists it
    /// under that version instead of looking for its quote here. nil on its own version, for a
    /// note about the whole plan, and while no plan is shown.
    func pin(for entry: TapeNote) -> NotePin? {
        guard let checkpoint, let version = versionOf(entry), version != checkpoint,
              let label = versionLabel(version) else { return nil }
        return NotePin(checkpoint: version, label: label)
    }

    /// "Show in that version": the plan the note was written on, scrolled to its quote with
    /// the quote flashed. A version already on screen just scrolls.
    func showInVersion(_ id: UUID) {
        guard let entry = notes.first(where: { $0.id == id }), let anchor = entry.note.anchor,
              let version = versionOf(entry) else { return }
        pendingReveal = Reveal(checkpoint: version, anchor: anchor)
        showPlan()
        if checkpoint == version { revealPending() } else { openCheckpoint(version) }
    }

    var summary: (chip: String?, tooltip: String?) { NotesRailModel.summary(pending: pendingCount, edits: edits) }

    /// A note written on another version is marked in this text only where its quote is found
    /// unchanged, and dimmed like a read one: the note stays labelled with its own version.
    var marks: [NoteMark] {
        var out = notes.compactMap { entry in
            entry.note.anchor.map { NoteMark(id: entry.id, kind: entry.note.kind, anchor: $0,
                                             consumed: entry.consumedBy != nil || pin(for: entry) != nil, draft: false) }
        }
        if let draft, let anchor = draft.anchor {
            out.append(NoteMark(id: draft.id, kind: draft.kind, anchor: anchor, consumed: false, draft: true))
        }
        return out
    }

    /// A different intake: nothing of the last one's carries over.
    func reset() {
        draft = nil
        sent = []
        removed = []
        tapeNotes = []
        edits = 0
        checkpoint = nil
        selection = nil
        pendingReveal = nil
        reportedLost = []
    }

    /// A toolbar choice on `range` of `text`. A kind starts a focused draft in the rail;
    /// Highlight (nil) is sent at once as an empty comment — the tint is the whole note.
    func choose(_ kind: NoteKind?, range: NSRange, in text: String) {
        let label = kind.map { NoteStyle.label($0) } ?? "Highlight"
        guard let checkpoint, let span = Range(range, in: text), !span.isEmpty else {
            Self.logger.debug("choose \(label, privacy: .public) refused: checkpoint \(self.checkpoint.map(String.init) ?? "nil", privacy: .public), range \(range.location),\(range.length) of \((text as NSString).length)")
            return
        }
        Self.logger.debug("choose \(label, privacy: .public) on checkpoint \(checkpoint), range \(range.location),\(range.length)")
        let anchor = NoteAnchor(checkpoint: checkpoint, selecting: span, in: text)
        guard let kind else { return submit(PlanNote(kind: .comment, note: "", anchor: anchor)) }
        begin(NoteDraft(kind: kind, anchor: anchor))
    }

    /// ✎ Annotate: a comment on the selection if there is one, else a note about the whole plan.
    func annotate() {
        if let selection, selection.length > 0 { return choose(.comment, range: selection, in: plan) }
        begin(NoteDraft(kind: .comment, anchor: nil))
    }

    /// The heatmap's "Annotate §N…": a comment anchored on that section's heading line, so the
    /// note sits beside the section and the next round is told which one — rather than on
    /// whatever happened to be selected. `section` is the heading line, trimmed (the heatmap's
    /// key); a heading no longer in the plan falls back to a note about the whole plan.
    func annotate(section: String) {
        let ns = plan as NSString
        var location = 0
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            let content = ns.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            if content.hasPrefix("#"), content == section || HeatmapModel.label(content) == HeatmapModel.label(section),
               let checkpoint,
               let heading = Range(NSRange(location: line.location, length: (content as NSString).length), in: plan) {
                // The trimmed line starts where the line does: a heading has no leading space.
                var anchor = NoteAnchor(checkpoint: checkpoint, selecting: heading, in: plan)
                // Its section is the one it heads — the constructor's "heading above the
                // quote" would name the section before it, and tell the round the wrong one.
                anchor.section = content
                return begin(NoteDraft(kind: .comment, anchor: anchor))
            }
            location = NSMaxRange(line)
        }
        begin(NoteDraft(kind: .comment, anchor: nil))
    }

    private func begin(_ next: NoteDraft) {
        commitDraft()
        draft = next
        Self.logger.debug("draft opened: \(next.kind.rawValue, privacy: .public)")
        showRail()
    }

    /// ⌘↩, or the draft's field losing focus: sent when it says something, dropped otherwise.
    func commitDraft() {
        guard let draft else { return }
        self.draft = nil
        guard NotesRailModel.draftCommits(kind: draft.kind, text: draft.text) else { return }
        submit(PlanNote(id: draft.id, kind: draft.kind, note: draft.text.trimmingCharacters(in: .whitespacesAndNewlines),
                        anchor: draft.anchor))
    }

    /// The draft's field losing focus: sent when it says something, so clicking back into the
    /// plan doesn't leave it hanging. An empty draft stays open — the human may only have gone
    /// for the type pop-up before typing — and goes with Esc, Cancel, or the next one begun.
    func draftLostFocus() {
        guard let draft, NotesRailModel.draftCommits(kind: draft.kind, text: draft.text) else { return }
        commitDraft()
    }

    /// Esc: nothing is sent.
    func cancelDraft() { draft = nil }

    /// Whether note `id` takes `kind` now: it is the draft, or pending and able to say something
    /// as that type. A consumed note can't be retyped: the round that read it read it as it was,
    /// no later round reads it again, and rewriting the record would only falsify it.
    func canSetKind(_ id: UUID, to kind: NoteKind) -> Bool {
        if draft?.id == id { return true }
        guard let entry = notes.first(where: { $0.id == id }), entry.consumedBy == nil else { return false }
        return entry.note.accepts(kind: kind)
    }

    /// The type pop-up on any card, at any time and without the field focused. The draft just
    /// changes; a committed pending note changes at once — shown now, sent as `.setNoteKind`, and
    /// undoable like the other note edits.
    func setKind(_ id: UUID, to kind: NoteKind) {
        if draft?.id == id { draft?.kind = kind; return }
        guard canSetKind(id, to: kind), let old = notes.first(where: { $0.id == id })?.note.kind, old != kind else { return }
        retyped[id] = kind
        marksChanged()
        send(.setNoteKind(id, kind))
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { $0.setKind(id, to: old) }
        undoManager.setActionName("Change Note Type")
    }

    func remove(_ id: UUID) {
        let note = notes.first { $0.id == id }?.note
        removed.insert(id)
        // Not only hidden: an optimistic note the tape never held would otherwise come back
        // the moment `prune` forgets the removal (it keeps only removals the tape still holds).
        sent.removeAll { $0.id == id }
        marksChanged()
        send(.removeNote(id))
        guard let note, let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { $0.submit(note) }
        // Undoing an add registers this as its redo, which is still "Add Note".
        undoManager.setActionName(undoManager.isUndoing ? "Add Note" : "Remove Note")
    }

    private func submit(_ note: PlanNote) {
        Self.logger.debug("note sent: \(note.kind.rawValue, privacy: .public), anchored \(note.anchor != nil)")
        removed.remove(note.id)
        if !sent.contains(where: { $0.id == note.id }) { sent.append(note) }
        marksChanged()
        send(.note(note))
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { $0.remove(note.id) }
        undoManager.setActionName(undoManager.isUndoing ? "Remove Note" : "Add Note")
    }

    // MARK: Ask threads

    private func bindThreads() {
        guard let threads else {
            threadPanel?.stop()
            threadPanel = nil
            threadWatch = nil
            switchWatch = nil
            return
        }
        // The detail pane binds on every update; the same intake keeps its model, whose polling
        // and open thread must not restart with each one.
        if threadPanel?.intakeID == threads.intakeID { return }
        threadPanel?.stop()
        let model = ThreadPanelModel(intakeID: threads.intakeID, reader: threads.reader, actions: .init(threads),
                                     headings: { [weak self] in self?.planHeadings() ?? [] },
                                     defaultsProvider: { threads.defaults() }, modelMenu: { threads.menu() })
        model.versionLabel = { [weak self] in self?.versionLabel($0) }
        threadPanel = model
        threadWatch = model.$snapshot.dropFirst().sink { [weak self] _ in
            // `$snapshot` publishes before the value lands; the rail reads it on the next turn.
            DispatchQueue.main.async { self?.threadsChanged() }
        }
        switchWatch = model.$selected.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.onThreadSwitched?() }
        }
        model.refresh()
    }

    private func threadsChanged() {
        threadRanges = [:]
        objectWillChange.send()
        geometry.bump()
        onThreadsChanged?()
    }

    /// The `#` headings of the plan on screen, in order: what the index sorts Open by.
    func planHeadings() -> [String] {
        var inFence = false
        var out: [String] = []
        plan.enumerateLines { line, _ in
            if line.hasPrefix("```") { inFence.toggle() }
            if !inFence, line.hasPrefix("#"), line.drop(while: { $0 == "#" }).first == " " { out.append(line) }
        }
        return out
    }

    /// Where a thread's quote is in the plan on screen; nil for a whole-plan thread or a quote
    /// the plan no longer holds. Kept until the text or the threads change.
    func threadRange(_ record: ThreadRecord) -> NSRange? {
        if let known = threadRanges[record.id] { return known }
        let found = record.anchor.note.flatMap { $0.locate(in: plan) }.map { NSRange($0, in: plan) }
        threadRanges[record.id] = .some(found)
        return found
    }

    /// ✦ Ask on `range` of `text`: the panel opens on a new thread about it, composer ready. A
    /// range that can't be anchored (no checkpoint, empty) asks about the whole plan instead.
    func ask(range: NSRange?, in text: String) {
        var anchor = ThreadAnchor.wholePlan
        if let range, let checkpoint, let span = Range(range, in: text), !span.isEmpty {
            anchor = ThreadAnchor(note: NoteAnchor(checkpoint: checkpoint, selecting: span, in: text))
        }
        threadPanel?.beginThread(on: anchor)
        showRail()
    }

    /// The block's thread (the newest open one anchored to the visual), else a new thread on it,
    /// with `prefill` in the composer when given: ✦ Ask on a block, and "＋ Another view…".
    func askAboutVisual(_ visualID: String, prefill: String?) {
        guard let panel = threadPanel else { return }
        let reader = threads?.reader
        if let thread = reader?.threads().last(where: { $0.anchor.visualID == visualID && $0.status != .resolved }) {
            panel.open(thread.id)
        } else {
            panel.beginThread(on: ThreadAnchor(visualID: visualID))
        }
        if let prefill { panel.composer = prefill }
        showRail()
    }

    /// What "＋ Another view…" puts in the composer: a `makeVisual` request the human finishes.
    static func anotherViewRequest(_ visualID: String) -> String {
        "Make another view of the visual \(visualID) (addAlternate), showing "
    }

    func makeVisualPrimary(_ visualID: String, revision: Int) {
        if let refusal = threads?.makeVisualPrimary(visualID, revision: revision) {
            PlanNotesController.logger.error("make primary refused: \(refusal.code, privacy: .public)")
        }
    }

    func makeSuggestedVisual(_ visualID: String, job: String) {
        if let refusal = threads?.makeSuggestedVisual(visualID, job: job) {
            PlanNotesController.logger.error("make it refused: \(refusal.code, privacy: .public)")
        }
    }

    /// Scrolls the plan to a thread's quote and flashes it: choosing a thread in the index.
    func reveal(thread record: ThreadRecord) {
        guard let anchor = record.anchor.note else { return }
        pendingReveal = Reveal(checkpoint: checkpoint ?? anchor.checkpoint, anchor: anchor)
        showPlan()
        revealPending()
    }

    /// Withdraws a note the agent left, as the human withdraws one.
    func withdrawNote(_ id: UUID) { remove(id) }

    /// The editor loaded or changed its text; `located` is where each mark's quote now is.
    func editorChanged(_ text: String, located: [UUID: NSRange] = [:]) {
        plan = text
        threadRanges = [:]
        self.located = located
        geometry.bump()
        reportLost(in: text)
    }

    /// A quote that can't be found in the very version it was selected in is not an expected
    /// outcome of the plan moving on (such a note is listed under its version instead): the tape
    /// and the plan disagree. Said once per note.
    private func reportLost(in text: String) {
        guard let checkpoint, !text.isEmpty else { return }
        for entry in notes where entry.note.anchor != nil && located[entry.id] == nil && pin(for: entry) == nil
            && reportedLost.insert(entry.id).inserted {
            Self.logger.error("note \(entry.id.uuidString, privacy: .public) cannot find its quote in checkpoint \(checkpoint), the version it was written on")
        }
    }

    /// The human's edit hunks on the plan head — `EditLayer.chip`'s count, from the plan section.
    func setEdits(_ count: Int) {
        if count != edits { edits = count }
    }

    /// Optimistic entries the tape now holds (or no longer holds, for removals) are dropped.
    private func prune() {
        let onTape = Set(tapeNotes.map(\.id))
        sent.removeAll { onTape.contains($0.id) }
        removed = removed.filter { onTape.contains($0) }
        // Settled once the tape shows the type, or the note has gone or been read; kept while
        // the note is still only a sent copy the tape doesn't hold.
        let held = Dictionary(tapeNotes.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let queued = Set(sent.map(\.id))
        retyped = retyped.filter { id, kind in
            if let entry = held[id] { return entry.consumedBy == nil && entry.note.kind != kind }
            return queued.contains(id)
        }
        marksChanged()
    }

    private func marksChanged() { onMarksChanged?() }
}

/// The notes rail (spec §7.3): the inspector's Notes mode while shaping. Cards sit beside
/// their quote's line and follow the editor as it scrolls; notes with no place in the text are
/// stacked at the top; the draft being written is a card like the others, focused.
struct NotesRail: View {
    @ObservedObject var controller: PlanNotesController
    /// "Refine 2" for the checkpoint that consumed a note.
    let roundName: (Int) -> String?
    /// Renders only: a draft that grabbed focus would take it from the editor and close the
    /// selection toolbar the picture is meant to show beside it.
    var focusesDraft = true

    var body: some View {
        if let model = controller.threadPanel {
            RailOrPanel(model: model, controller: controller, rail: { rail }, focusesComposer: focusesDraft)
        } else {
            rail
        }
    }

    private var rail: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // The rail has no minimum height of its own: the lane fills what the column has and
            // clips the rest, so it says so here. SwiftUI takes a window's minimum size from its
            // content measured at a zero proposal, and at zero width each card's wrapped text
            // runs a character a line — three unplaced notes asked for a 3,322 pt window. A window
            // that could not grow that tall laid out taller than itself, anchored at the bottom,
            // and every column's top went off screen: blank sidebar, blank Intakes list, a plan
            // that would not scroll to its top (`testTheNotesRailLeavesTheWindowItsHeight`).
            NotesLane(controller: controller, geometry: controller.geometry, roundName: roundName, focusesDraft: focusesDraft)
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .clipped()
            Divider()
            // Not `fixedSize(vertical:)`, for the same reason: it wrapped to 618 pt at zero
            // width. The lane is the flexible child, so the line still gets its full height.
            Text("Notes and your edits go to the next round when it starts.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notes-rail")
    }

    private var header: some View {
        let pending = controller.pendingCount
        return HStack(spacing: 8) {
            Text("Notes").fontWeight(.semibold)
            if pending > 0 {
                Text("\(pending) for the next round").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let model = controller.threadPanel { ThreadsHeaderButton(model: model) }
            Button { controller.annotate() } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .help("Add a note about the whole plan (⌥⌘A)")
                .accessibilityLabel("Add Note")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .frame(height: 38)
    }
}

/// The rail's body: the unplaced cards stacked at the top, then the aligned lane.
private struct NotesLane: View {
    @ObservedObject var controller: PlanNotesController
    @ObservedObject var geometry: NotesGeometry
    let roundName: (Int) -> String?
    let focusesDraft: Bool
    /// The lane's top edge in window coordinates (y up) — what turns a line's window Y into a
    /// card offset. Measured by an AppKit probe so both sides use the same coordinate system.
    @State private var laneTop: CGFloat?
    @State private var heights: [UUID: CGFloat] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let gap: CGFloat = 8
    private static let inset: CGFloat = 10
    private static let otherVersionsHeight: CGFloat = 220

    var body: some View {
        let cards = self.cards
        // Notes written on another version have no line here: they are listed after the lane,
        // so the stack above it stays small enough to leave the placed cards beside their lines.
        let pinned = cards.filter { $0.pin != nil }
        let here = cards.filter { $0.pin == nil }
        let placed = NotesRailModel.layout(here, heights: heights, minGap: Self.gap)
        let stacked = here.filter { placed[$0.id] == nil }
        // The lane stays while any card of this version has a quote to sit beside, even before it
        // is measured: the probe in it is what measures.
        let hasLane = here.contains { $0.quote != nil && !$0.detached } || cards.isEmpty
        VStack(spacing: 0) {
            if !stacked.isEmpty {
                VStack(spacing: Self.gap) {
                    ForEach(stacked) { card(for: $0) }
                }
                .padding(Self.inset)
            }
            if hasLane {
                // A fixed card width: offset cards in a bare ZStack sized the stack to their own
                // ideal widths, which ran past the column's edges and clipped the trash buttons.
                GeometryReader { lane in
                    ZStack(alignment: .topLeading) {
                        ForEach(here.filter { placed[$0.id] != nil }) { card in
                            self.card(for: card)
                                .frame(width: max(lane.size.width - 2 * Self.inset, 0))
                                .offset(x: Self.inset, y: placed[card.id] ?? 0)
                        }
                        if cards.isEmpty {
                            InspectorPlaceholder(title: "No Notes",
                                                 message: "Select text in the plan to comment on it, ask about it, or ask for a change.")
                                .padding(.horizontal, Self.inset)
                        }
                    }
                    .frame(width: lane.size.width, height: lane.size.height, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(WindowTopProbe { top in if laneTop.map({ abs($0 - top) > 0.5 }) ?? true { laneTop = top } })
                .clipped()
            }
            if !pinned.isEmpty {
                let expanded = NotesRailModel.otherVersionsExpanded(choice: controller.otherVersionsExpanded, hasOwnNotes: !here.isEmpty)
                Divider()
                Button { controller.otherVersionsExpanded = !expanded } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pin")
                        Text(NotesRailModel.otherVersionsTitle(pinned))
                        Spacer(minLength: 0)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").imageScale(.small)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "expanded" : "collapsed")
                .accessibilityIdentifier("notes-other-versions-toggle")
                if expanded {
                    ScrollView {
                        VStack(spacing: Self.gap) {
                            ForEach(Array(pinned.enumerated()), id: \.element.id) { i, card in
                                // A version's notes sit under its name, which says once what plan they are about.
                                if let pin = card.pin, i == 0 || pinned[i - 1].pin != pin { VersionHeader(pin: pin) }
                                self.card(for: card)
                            }
                        }
                        .padding(Self.inset)
                    }
                    // Its own scroll area, after the lane, never over it: a card of this version
                    // beside its line stays where its line is. With nothing to line up it takes the rail.
                    .frame(maxHeight: hasLane ? Self.otherVersionsHeight : .infinity, alignment: .top)
                    .accessibilityIdentifier("notes-other-versions")
                }
            }
        }
        .onPreferenceChange(CardHeightKey.self) { if $0 != heights { heights = $0 } }
        // The cards sliding to make room for a draft is motion, so Reduce Motion drops it (spec
        // §2): they move into place at once.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: controller.draft?.id)
    }

    /// The draft rides along as a pending note so it is placed and ordered like one.
    private var cards: [NoteCardModel] {
        var notes = controller.notes
        if let draft = controller.draft {
            notes.append(TapeNote(note: PlanNote(id: draft.id, kind: draft.kind, note: draft.text, anchor: draft.anchor),
                                  consumedBy: nil))
        }
        let lineTop = controller.lineTop
        let located = controller.located
        let lineY: (NSRange) -> CGFloat? = { range in
            guard let laneTop, let lineTop, let y = lineTop(range) else { return nil }
            return laneTop - y
        }
        var cards = NotesRailModel.cards(notes: notes, located: { located[$0.id] }, pinned: { controller.pin(for: $0) }, lineY: lineY)
        guard let model = controller.threadPanel else { return cards }
        // A note an agent left says which thread it came from.
        let origins: [UUID: ThreadID] = notes.reduce(into: [:]) { out, entry in
            if case .thread(let id)? = entry.note.source { out[entry.id] = id }
        }
        for at in cards.indices {
            if let thread = origins[cards[at].id], let record = model.record(thread) { cards[at].fromThread = record.title }
        }
        // Ask cards sit where their quote is, like notes; one with no quote in this version (or
        // about the whole plan) goes to the stack at the top. A resolved thread has left the rail.
        for record in model.snapshot.threads where record.status != .resolved {
            guard let ask = model.card(for: record.id) else { continue }
            cards.append(NoteCardModel(id: record.id.raw, kind: .comment, quote: nil, note: "",
                                       anchorY: controller.threadRange(record).flatMap(lineY), detached: false,
                                       consumed: false, ask: ask))
        }
        return cards
    }

    @ViewBuilder
    private func card(for card: NoteCardModel) -> some View {
        Group {
            if let ask = card.ask {
                AskCard(card: ask, open: { openThread(ask.id) },
                        repropose: ask.pill == .stale ? staleDiff(ask.id).map { diff in { controller.threadPanel?.repropose(diff) } } : nil)
            } else if let draft = controller.draft, draft.id == card.id {
                NoteDraftCard(controller: controller, quote: card.quote, focusOnAppear: focusesDraft)
            } else {
                let consumedBy = card.consumed ? controller.notes.first { $0.id == card.id }?.consumedBy : nil
                NoteCard(card: card, readBy: consumedBy.flatMap(roundName),
                         onShow: card.pin == nil ? nil : { controller.showInVersion(card.id) },
                         onRemove: card.consumed ? nil : { controller.remove(card.id) },
                         canChange: { controller.canSetKind(card.id, to: $0) },
                         onChange: { controller.setKind(card.id, to: $0) })
            }
        }
        .background(GeometryReader { geo in
            Color.clear.preference(key: CardHeightKey.self, value: [card.id: geo.size.height])
        })
    }
}

extension NotesLane {
    fileprivate func openThread(_ id: ThreadID) {
        guard let model = controller.threadPanel else { return }
        model.open(id)
        if let record = model.record(id) { controller.reveal(thread: record) }
    }

    fileprivate func staleDiff(_ id: ThreadID) -> ThreadDiff? {
        controller.threadPanel?.diffs(id).last { $0.state == .stale }
    }
}

private struct CardHeightKey: PreferenceKey {
    static let defaultValue: [UUID: CGFloat] = [:]
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The quoted text with a bar in the highlight's colour, clipped to one line.
private struct QuoteLine: View {
    let quote: String
    let kind: NoteKind

    var body: some View {
        Text(quote.replacingOccurrences(of: "\n", with: " "))
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, 7)
            .overlay(alignment: .leading) {
                Rectangle().fill(Color(nsColor: NoteStyle.highlight)).frame(width: 3)
            }
    }
}

private struct KindTag: View {
    let kind: NoteKind
    /// A Highlight is an empty comment; it says what the human did.
    var highlight = false
    /// The pop-up arrows of a tag that can be changed.
    var changeable = false

    /// The kind's symbol and word on a neutral capsule — the only place a card says its kind.
    var body: some View {
        HStack(spacing: 4) {
            Label(highlight ? "Highlight" : NoteStyle.label(kind), systemImage: highlight ? "highlighter" : NoteStyle.symbol(kind))
                .labelStyle(.titleAndIcon)
            if changeable { Image(systemName: "chevron.up.chevron.down").imageScale(.small) }
        }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

/// A card's type tag as a pop-up: any pending note's type changes from here without the text
/// field having focus. A note a round has read shows the same tag disabled, saying why in its
/// help — the control is never silently gone.
private struct KindMenu: View {
    let card: NoteCardModel
    let canChange: (NoteKind) -> Bool
    let onChange: (NoteKind) -> Void

    static let lockedHelp = "A round has already read this note, and no later round reads it again, so changing its type would change nothing."

    var body: some View {
        Menu {
            ForEach(NoteStyle.kinds, id: \.self) { kind in
                Button { onChange(kind) } label: {
                    Label(NoteStyle.label(kind), systemImage: kind == card.kind ? "checkmark" : NoteStyle.symbol(kind))
                }
                .disabled(!canChange(kind))
            }
        } label: {
            KindTag(kind: card.kind, highlight: card.kind == .comment && card.note.isEmpty, changeable: true)
        }
        // `.button` with a plain button style keeps the tag's own capsule; `.borderlessButton`
        // draws only the label's text and drops its shape.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(card.consumed)
        .help(card.consumed ? Self.lockedHelp : "Change the note type")
        .accessibilityLabel("Note type")
        .accessibilityValue(NoteStyle.label(card.kind))
        .accessibilityIdentifier("note-kind-menu")
    }
}

/// "On Draft · Round 0": the quiet heading over the notes written on that version of the plan.
private struct VersionHeader: View {
    let pin: NotePin

    var body: some View {
        Label("On \(pin.label)", systemImage: "pin")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("note-version-header")
    }
}

private struct NoteCard: View {
    let card: NoteCardModel
    let readBy: String?
    /// "Show in that version", on a note written on another version of the plan.
    var onShow: (() -> Void)?
    let onRemove: (() -> Void)?
    let canChange: (NoteKind) -> Bool
    let onChange: (NoteKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if card.detached {
                Label("Can't find this text any more", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let quote = card.quote { QuoteLine(quote: quote, kind: card.kind) }
            if !card.note.isEmpty {
                Text(card.note)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let thread = card.fromThread {
                Text("✦ from thread “\(thread)”")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }
            if let onShow {
                Button(action: onShow) { Label("Show in that version", systemImage: "arrow.turn.up.right") }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Open the plan this note was written on, scrolled to its quote")
                    .accessibilityIdentifier("note-show-in-version")
            }
            HStack(spacing: 6) {
                KindMenu(card: card, canChange: canChange, onChange: onChange)
                if let readBy { Text("Read by \(readBy)").font(.caption).foregroundStyle(.tertiary) }
                Spacer(minLength: 0)
                if let onRemove {
                    Button(action: onRemove) { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tertiary)
                        .help("Remove this note")
                        .accessibilityLabel("Remove Note")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.separator))
        .opacity(card.consumed ? 0.5 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [NoteStyle.label(card.kind)]
        if let quote = card.quote { parts.append("on “\(quote)”") }
        if let pin = card.pin { parts.append("written on \(pin.label)") }
        if card.detached { parts.append("can't find this text any more") }
        if !card.note.isEmpty { parts.append(card.note) }
        if let readBy { parts.append("read by \(readBy)") }
        return parts.joined(separator: ", ")
    }
}

/// The note being written: its field focused, its kind switchable, sent with ⌘↩ (or when focus
/// leaves with something written), dropped with Esc. Never a modal (spec §2: panels, not sheets,
/// for repeated input).
private struct NoteDraftCard: View {
    @ObservedObject var controller: PlanNotesController
    let quote: String?
    let focusOnAppear: Bool
    @FocusState private var focused: Bool

    var body: some View {
        let kind = controller.draft?.kind ?? .comment
        let text = controller.draft?.text ?? ""
        VStack(alignment: .leading, spacing: 7) {
            if let quote { QuoteLine(quote: quote, kind: kind) }
            TextField(NoteStyle.placeholder(kind), text: Binding(get: { controller.draft?.text ?? "" },
                                                                 set: { controller.draft?.text = $0 }),
                      axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(2...8)
                .focused($focused)
                .dropsFilePaths(into: Binding(get: { controller.draft?.text ?? "" }, set: { controller.draft?.text = $0 }),
                                projectPath: controller.projectPath)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.7)))
                .accessibilityIdentifier("note-draft-field")
            HStack(spacing: 6) {
                // A pop-up, not the mockup's segments: five segments need more than the
                // inspector's 300 pt minimum and pushed the card past the column's edge.
                Picker("Kind", selection: Binding(get: { controller.draft?.kind ?? .comment },
                                                  set: { controller.draft?.kind = $0 })) {
                    ForEach(NoteStyle.kinds, id: \.self) { Text(NoteStyle.label($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("note-draft-kind")
                Spacer(minLength: 0)
                Button("Cancel") { controller.cancelDraft() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Note") { controller.commitDraft() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!NotesRailModel.draftCommits(kind: kind, text: text))
                    .accessibilityIdentifier("note-draft-add")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.accentColor.opacity(0.6)))
        .shadow(color: Color.accentColor.opacity(0.25), radius: 3)
        .onAppear { if focusOnAppear { DispatchQueue.main.async { focused = true } } }
        // Blur sends a draft that says something — clicking back into the plan to select the
        // next passage must not leave it hanging unsent. The committed card keeps its type
        // pop-up, so nothing locks when the field loses focus.
        .onChange(of: focused) { was, now in if was && !now { controller.draftLostFocus() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("note-draft")
    }
}

/// Reports its view's top edge in window coordinates (y up) whenever it lays out or moves
/// window — the rail's half of lining cards up with the editor's lines, measured the way the
/// editor measures its own (`NSView.convert(_:to: nil)`), so the two can't disagree about
/// where the window's origin is.
private struct WindowTopProbe: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ProbeView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var last: CGFloat?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); report() }
        override func layout() { super.layout(); report() }

        func report() {
            guard window != nil else { return }
            let top = convert(bounds, to: nil).maxY
            guard top != last else { return }
            last = top
            // Async: this runs inside a layout or view update, where SwiftUI state can't change.
            let onChange = onChange
            DispatchQueue.main.async { onChange?(top) }
        }
    }
}
