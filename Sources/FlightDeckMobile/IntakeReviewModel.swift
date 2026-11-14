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

    /// "task · P2", the row's second line.
    static func facts(_ task: WireReviewTask) -> String {
        [task.type, task.priority.map { "P\($0)" }].compactMap { $0 }.joined(separator: " · ")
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
    var sendBack = SendBackDraft()
    /// Presentation state lives here, not in the screen, so it is set by decisions a test can make.
    var showingSendBack = false
    var confirmingRelease = false
    /// A drop that would take linked items with it, held until the person says yes.
    var confirmingDrop: WireReviewTask?
    /// Map or List, kept per intake so going into a task and back leaves the choice alone.
    var taskView: ReviewTaskView = .map
    /// The wave page the map shows; nil before the first swipe (the first page).
    private(set) var mapPage: Int?
    /// The task last opened on the map. A page it is not on opens `ReviewWaveMap.selection`.
    private(set) var mapFocus: String?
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
        failure = nil
    }

    func task(_ id: String) -> WireReviewTask? { review?.tasks.first { $0.id == id } }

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
        mapPage = nil
        mapFocus = nil
        lastCue = nil
    }
}
