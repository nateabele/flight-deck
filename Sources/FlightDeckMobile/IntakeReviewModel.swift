import FleetKit
import Foundation

@MainActor
protocol ReviewFetching: AnyObject {
    func intakeReview(_ id: UUID, then: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void)
}

/// What the review screen groups its rows into, decided here so a test can run it. The Mac's
/// words and gate arrive in `WireReleaseReview`; this only sorts the rows.
struct ReviewLayout: Equatable {
    /// Drifted and not yet confirmed or dropped: the rows that block Release.
    let needsDecision: [WireReviewTask]
    /// The task is gone from the graph; release leaves it out, and there is nothing to decide.
    let cannotWrite: [WireReviewTask]
    /// Everything else, in the Mac's order, dropped rows (struck, with Undo) among them.
    let tasks: [WireReviewTask]

    init(_ review: WireReleaseReview) {
        var decide: [WireReviewTask] = [], gone: [WireReviewTask] = [], rest: [WireReviewTask] = []
        for task in review.tasks {
            if task.isDropped { rest.append(task); continue }
            switch (task.drift?.kind, task.drift?.confirmed) {
            case ("drifted"?, false?): decide.append(task)
            case ("impossible"?, _): gone.append(task)
            default: rest.append(task)
            }
        }
        needsDecision = decide; cannotWrite = gone; tasks = rest
    }

    /// "Also drops 2 linked items" — what dropping `task` takes with it; nil when it takes nothing.
    static func alsoDrops(_ task: WireReviewTask) -> String? {
        task.alsoDrops > 0 ? "Also drops \(task.alsoDrops) linked \(task.alsoDrops == 1 ? "item" : "items")" : nil
    }

    /// "task · P2 · held by PinkPelican", the row's second line. A holder only once released.
    static func facts(_ task: WireReviewTask) -> String {
        [task.type, task.priority.map { "P\($0)" }, task.holder.map { "held by \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    /// Only a plan in review is edited from the phone. Released, its tasks are the swarm's: no
    /// Drop, Undo or Send Back, only what they are doing.
    static func isEditable(_ review: WireReleaseReview) -> Bool { review.state == "review" }

    /// What a row or card offers, in order: Undo on a dropped one, else Drop and (for a plan with
    /// rounds) Send Back…; nothing once released.
    static func actions(_ task: WireReviewTask, in review: WireReleaseReview) -> [ReviewRowAction] {
        guard isEditable(review) else { return [] }
        if task.isDropped { return [.undo] }
        return review.canSendBack ? [.drop, .sendBack] : [.drop]
    }

    /// The line over a released plan's Map and List while any agent waits on you, naming the agent and
    /// the task ("QuietChapel is waiting on you: “Wire the cache”"); nil while none does.
    static func blockedLine(_ review: WireReleaseReview) -> String? {
        let blocked = review.tasks.compactMap { task in task.blocker.map { (task, $0) } }
        guard let (task, blocker) = blocked.first else { return nil }
        if blocked.count == 1 { return "\(blocker.agentName) is waiting on you: “\(task.title)”" }
        return "\(blocked.count) tasks blocked, waiting on you: \(blocker.agentName) on “\(task.title)” and \(blocked.count - 1) more"
    }

    /// The small badges under a row's title, in reading order.
    static func badges(_ task: WireReviewTask) -> [String] {
        var out: [String] = []
        if task.revised { out.append("Revised") }
        if task.reviewEdited { out.append("Edited on Mac") }
        if task.waitsForRelease { out.append("Waits for release") }
        return out
    }
}

enum ReviewRowAction: Hashable { case drop, undo, sendBack }

/// A task's status as the Mac's task views draw it: the word and its colour, with an agent
/// waiting on a person drawn as Blocked in red over whatever the graph says.
struct TaskStatusStyle: Equatable {
    enum Tint: Equatable { case green, orange, blue, gray, secondary, red }
    let word: String
    let tint: Tint

    /// nil for a review from a Mac that sends no status.
    static func make(_ task: WireReviewTask) -> TaskStatusStyle? {
        if task.blocker != nil { return TaskStatusStyle(word: "Blocked", tint: .red) }
        return make(status: task.status)
    }

    static func make(status: String?) -> TaskStatusStyle? {
        guard let word = ReviewWaveMap.statusWord(status) else { return nil }
        let tint: Tint = switch status {
        case "ready": .green
        case "blocked": .orange
        case "inProgress": .blue
        case "done": .gray
        default: .secondary
        }
        return TaskStatusStyle(word: word, tint: tint)
    }
}

/// The answers to one blocked agent's form and the note, as the wire carries them
/// (`FleetCommand.intakeBlockerReply`): a choice's option, a multi's options in the form's
/// order, a check's `"true"`, a text's value. Kept on the review model per task, so a refresh
/// (every 1.5 s while the task moves) never wipes what is being typed; a new block on the task
/// (`key`) starts afresh. The Mac words the reply; this only collects it.
struct BlockerDraft: Equatable {
    let key: String
    var answers: [String: [String]] = [:]
    var note = ""

    func choice(_ field: WireBlockerField) -> String? { answers[field.id]?.first }
    mutating func choose(_ option: String?, in field: WireBlockerField) { answers[field.id] = option.map { [$0] } ?? [] }

    func picked(_ option: String, in field: WireBlockerField) -> Bool { answers[field.id]?.contains(option) ?? false }
    mutating func pick(_ option: String, _ on: Bool, in field: WireBlockerField) {
        var set = Set(answers[field.id] ?? [])
        if on { set.insert(option) } else { set.remove(option) }
        answers[field.id] = field.options.filter(set.contains)
    }

    func checked(_ field: WireBlockerField) -> Bool { answers[field.id] == ["true"] }
    mutating func check(_ on: Bool, _ field: WireBlockerField) { answers[field.id] = on ? ["true"] : [] }

    func text(_ field: WireBlockerField) -> String { answers[field.id]?.first ?? "" }
    mutating func setText(_ text: String, _ field: WireBlockerField) { answers[field.id] = [text] }

    /// What is sent: the form's fields that have an answer, nothing else.
    func wire(_ fields: [WireBlockerField]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for field in fields {
            guard let values = answers[field.id], !values.isEmpty else { continue }
            if values.count == 1, values[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            out[field.id] = values
        }
        return out
    }

    /// The Mac refuses an empty reply in words; this only keeps Send from offering one.
    func canSend(_ fields: [WireBlockerField]) -> Bool {
        !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !wire(fields).isEmpty
    }
}

/// The Release button as decisions: its words, whether it can be pressed, and why it cannot.
struct ReleaseButtonModel: Equatable {
    let title: String
    let enabled: Bool
    let busy: Bool
    /// Shown under the button while it is blocked, in the Mac's words.
    let help: String?

    static func make(_ review: WireReleaseReview, inFlight: Set<IntakeAction>, live: Bool) -> ReleaseButtonModel {
        let busy = inFlight.contains(.release)
        return ReleaseButtonModel(title: busy ? "Releasing…" : review.releaseButton,
                                  enabled: live && !busy && review.canRelease, busy: busy,
                                  help: review.canRelease ? nil : review.releaseHelp)
    }
}

/// The Send Back… sheet's draft: a note and the tasks ticked. Kept on the review model, in memory,
/// so closing the sheet by accident does not lose a paragraph.
struct SendBackDraft: Equatable {
    var note = ""
    var chosen: Set<String> = []

    /// The Mac refuses a blank note and an empty selection in words; this only keeps the button
    /// from offering what it knows will be refused.
    var canSend: Bool { !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !chosen.isEmpty }

    /// Ticked tasks that are still in the plan and not dropped, in the plan's order.
    func chosenIDs(in review: WireReleaseReview) -> [String] {
        review.tasks.filter { !$0.isDropped && chosen.contains($0.id) }.map(\.id)
    }
}

/// One intake's Review and Release content: the Mac's read, refreshed when the detail moves and
/// after every command's ack. A read in flight when another is asked for is followed by one more,
/// never replaced by it: the answer to an older ask must not stand over a newer edit.
@MainActor
@Observable
final class IntakeReviewModel {
    let id: UUID
    private(set) var review: WireReleaseReview?
    /// Why the last read failed, in words; cleared by a read that lands.
    private(set) var failure: String?
    /// When `review` arrived: a running task's elapsed time is as of then, and the badge counts on.
    private(set) var receivedAt = Date()
    var sendBack = SendBackDraft()
    /// Presentation state lives here, not in the screen, so it is set by decisions a test can make.
    var showingSendBack = false
    var confirmingRelease = false
    /// A drop that would take linked items with it, held until the person says yes.
    var confirmingDrop: WireReviewTask?
    /// Map or List, kept per intake so going into a task and back leaves the choice alone.
    var taskView: ReviewTaskView = .map
    /// Now, Map or List over a released plan; nil until chosen, which is `ReleasedNowModel.defaultTab`.
    var releasedTab: ReleasedTab?
    /// The Now view's collapsed sections the person opened ("waiting", "done").
    var nowExpanded: Set<String> = []
    /// The task whose blocked agent the Reply sheet is answering (node id).
    var replying: String?
    /// The wave page the map shows; nil before the first swipe (the first page).
    private(set) var mapPage: Int?
    /// The task last opened on the map. A page it is not on opens `ReviewWaveMap.selection`.
    private(set) var mapFocus: String?
    /// Answers to blocked agents being written, by task (node id).
    private(set) var blockerDrafts: [String: BlockerDraft] = [:]
    /// The states the phone reads a review for: the plan in review, and release under way or done.
    static let states = ["review", "releasing", "released", "partiallyReleased"]
    @ObservationIgnored private weak var fetcher: ReviewFetching?
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var lastCue: String?

    init(id: UUID, fetcher: ReviewFetching?) {
        self.id = id
        self.fetcher = fetcher
    }

    /// Seeds a read (the render harness; a test).
    func load(_ review: WireReleaseReview) {
        self.review = review
        receivedAt = Date()
        failure = nil
    }

    /// The plan's task, or an existing one only an edge names (an external gate), shown read-only.
    func task(_ id: String) -> WireReviewTask? {
        if let task = review?.tasks.first(where: { $0.id == id }) { return task }
        guard let c = review?.contextTasks?.first(where: { $0.id == id }) else { return nil }
        // The task screen lists what it waits on and what waits on it by title.
        let title = { (id: String) in self.review?.tasks.first { $0.id == id }?.title ?? self.review?.contextTasks?.first { $0.id == id }?.title ?? id }
        return WireReviewTask(op: -1, id: c.id, title: c.title, origin: "existing", dependsOn: c.dependsOnIDs.map(title),
                              neededBy: c.neededByIDs.map(title), shownID: c.shownID, wave: c.wave,
                              dependsOnIDs: c.dependsOnIDs, neededByIDs: c.neededByIDs, status: c.status)
    }

    // MARK: - Blocked agents

    /// The draft for `task`'s block: the one being written, unless the block it was written for
    /// has been replaced by another.
    func blockerDraft(_ task: String, for blocker: WireTaskBlocker) -> BlockerDraft {
        if let draft = blockerDrafts[task], draft.key == blocker.key { return draft }
        return BlockerDraft(key: blocker.key)
    }

    func setBlockerDraft(_ draft: BlockerDraft, for task: String) { blockerDrafts[task] = draft }

    /// Sent: the answers went to the agent.
    func clearBlockerDraft(_ task: String) { blockerDrafts[task] = nil }

    // MARK: - Wave map

    /// The page the map shows, held inside the map as it is now.
    /// The open task's page while it is still in the map, so a new payload that renumbers the
    /// pages keeps the task in view; else the page last turned to.
    func shownPage(in map: ReviewWaveMap) -> Int {
        if let focus = map.item(mapFocus) { return focus.wave }
        return min(max(mapPage ?? 0, 0), max(map.pageCount - 1, 0))
    }

    /// The page swiped (or scrolled) to. The open task follows the line from the one open on
    /// the page left — which may only have been shown, never tapped — so it is the shown one,
    /// not `mapFocus`, that the swipe starts from.
    func turn(to page: Int?, in map: ReviewWaveMap) {
        guard let page else { return }
        let from = map.selection(on: shownPage(in: map), focus: mapFocus)
        mapPage = page
        mapFocus = map.selection(on: page, focus: from)
    }

    /// A tap on a collapsed row.
    func select(_ id: String, in map: ReviewWaveMap) {
        guard let item = map.item(id), item.selectable else { return }
        mapFocus = id
        mapPage = item.wave
    }

    /// A tap on a chip: the chip's page, its task open. The focus moves first, so the page turn
    /// finds it already there and applies no swipe rule over it.
    func hop(to id: String, in map: ReviewWaveMap) {
        guard let hop = map.hop(to: id) else { return }
        mapFocus = hop.task
        mapPage = hop.page
    }

    /// The detail moved: read again when its etag (which carries `reviewTag`, so an edit made on
    /// the Mac too) or state differs from the last read asked for. Only a Mac that licenses it.
    func observe(_ detail: WireIntakeDetail?) {
        guard let detail, detail.review == true,
              Self.states.contains(detail.summary.state) else { return }
        let cue = detail.etag + detail.summary.state
        guard cue != lastCue else { return }
        lastCue = cue
        refresh()
    }

    func refresh() {
        guard let fetcher else { return }
        guard !inFlight else { again = true; return }
        inFlight = true
        fetcher.intakeReview(id) { [weak self] result in
            guard let self else { return }
            self.inFlight = false
            switch result {
            case .success(let fresh):
                self.review = fresh
                self.receivedAt = Date()
                self.failure = nil
            case .failure(.disconnected):
                break
            case .failure(.server(code: "intake_moved_on")):
                // Not in review any more: the detail says what it is now.
                self.review = nil
                self.failure = nil
            case .failure(let error):
                self.failure = CommandCopy.message(for: error)
            }
            if self.again {
                self.again = false
                self.refresh()
            }
        }
    }

    /// Forget the read (unpair).
    func reset() {
        review = nil
        failure = nil
        sendBack = SendBackDraft()
        showingSendBack = false
        confirmingRelease = false
        confirmingDrop = nil
        taskView = .map
        releasedTab = nil
        nowExpanded = []
        replying = nil
        mapPage = nil
        mapFocus = nil
        blockerDrafts = [:]
        lastCue = nil
    }
}
