import FleetKit
import Foundation

/// The review's tasks as the phone's wave map draws them: one page per wave (wave 1 can start
/// now), one task open on each page, and the lines that cross each page's edges — dependencies
/// coming in from the waves before on the left, the tasks that need it going out to the waves
/// after on the right. Decided here so a test can run it; the view only lays it out.
///
/// The waves and edges are the Mac's (`WireReviewTask.wave`, `dependsOnIDs`, `neededByIDs`, and
/// `contextTasks` for the existing tasks only an edge names). A review from a Mac that sends none
/// of that has no map (`init` is nil), and the phone shows the list alone.
struct ReviewWaveMap: Equatable {
    struct Item: Equatable, Identifiable {
        let id: String
        let title: String
        let shownID: String?
        /// The page: 0-based, with any wave nothing sits in squeezed out.
        let wave: Int
        /// The Mac's wave (`WireReviewTask.wave`), which `WireWaveSpan` is keyed by.
        let macWave: Int
        let status: String?
        /// Ids on earlier pages, in the Mac's order; an edge to a task the map does not hold, or
        /// one that does not run backwards (a cycle validation refuses), draws no line.
        let dependsOn: [String]
        /// Ids on later pages, in the Mac's order.
        let neededBy: [String]
        /// The plan's row; nil for an existing task the plan only names (context).
        let task: WireReviewTask?

        var isContext: Bool { task == nil }
        var isDropped: Bool { task?.isDropped ?? false }
        /// A dropped row offers Undo and nothing else, so it never opens.
        var selectable: Bool { !isDropped }
    }

    /// One line crossing a page edge. `task` is the end on this page, `other` the one off it.
    struct Line: Equatable, Hashable {
        let task: String
        let other: String
        /// It belongs to the open task: bright, and run into that task's chip.
        let lit: Bool
    }

    /// Where a chip goes: the page its task is on, and the task to open there.
    struct Hop: Equatable {
        let page: Int
        let task: String
    }

    /// Pages in wave order; each page's items in the Mac's order (dependency order).
    let pages: [[Item]]
    private let byID: [String: Item]
    /// Each wave's span in minutes by the Mac's wave; empty from a Mac that predates task ETAs.
    private let spans: [Int: Int]
    /// "~2h 45m at 3 agents", for a plan still in review; released, the progress line says it.
    let etaLine: String?
    /// The plan's waves: the Mac's count when it sent one, else the last wave any task is in.
    private let waveCount: Int

    init?(_ review: WireReleaseReview) {
        guard !review.tasks.isEmpty, review.tasks.allSatisfy({ $0.wave != nil && $0.dependsOnIDs != nil && $0.neededByIDs != nil })
        else { return nil }
        typealias Raw = (id: String, title: String, shownID: String?, wave: Int, status: String?,
                         dependsOn: [String], neededBy: [String], task: WireReviewTask?)
        var raw: [Raw] = review.tasks.map {
            ($0.id, $0.title, $0.shownID, $0.wave!, $0.status, $0.dependsOnIDs!, $0.neededByIDs!, $0)
        }
        let known = Set(raw.map(\.id))
        raw += (review.contextTasks ?? []).filter { !known.contains($0.id) }.map {
            ($0.id, $0.title, $0.shownID, $0.wave, $0.status, $0.dependsOnIDs, $0.neededByIDs, nil)
        }
        let page = Dictionary(uniqueKeysWithValues: Set(raw.map(\.wave)).sorted().enumerated().map { ($1, $0) })
        let waveOf = Dictionary(raw.map { ($0.id, page[$0.wave]!) }, uniquingKeysWith: { a, _ in a })
        var pages = [[Item]](repeating: [], count: page.count)
        var byID: [String: Item] = [:]
        for r in raw where byID[r.id] == nil {
            let w = waveOf[r.id]!
            let item = Item(id: r.id, title: r.title, shownID: r.shownID, wave: w, macWave: r.wave, status: r.status,
                            dependsOn: r.dependsOn.filter { waveOf[$0].map { $0 < w } ?? false },
                            neededBy: r.neededBy.filter { waveOf[$0].map { $0 > w } ?? false }, task: r.task)
            pages[w].append(item)
            byID[r.id] = item
        }
        self.pages = pages
        self.byID = byID
        waveCount = review.projectETA?.waveCount ?? (raw.map(\.wave).max() ?? 0) + 1
        spans = Dictionary((review.waveSpans ?? []).map { ($0.wave, $0.minutes) }, uniquingKeysWith: { a, _ in a })
        // Nothing left to run is no ETA, not "~5m".
        etaLine = review.state == "review"
            ? review.projectETA.flatMap { $0.minutes > 0 ? ETAFormat.reviewLine(minutes: Double($0.minutes), cap: $0.cap) : nil } : nil
    }

    var pageCount: Int { pages.count }

    func item(_ id: String?) -> Item? { id.flatMap { byID[$0] } }

    /// "Wave 2 of 3", with the wave's span when the Mac sent it: "Wave 2 of 3 · ~40m". Pages are
    /// named by their planned wave, as the Mac and the released "wave n of N" line count them, so
    /// a squeezed-out wave leaves a gap in the numbers rather than renumbering the rest.
    func title(page: Int) -> String {
        guard let wave = pages.indices.contains(page) ? pages[page].first?.macWave : nil else { return "" }
        return ETAFormat.waveLabel(wave + 1, of: waveCount, span: spans[wave].map(Double.init))
    }

    /// The neighbour's name for the header's side buttons; nil past either end.
    func neighbour(of page: Int, by step: Int) -> String? {
        pages.indices.contains(page + step) ? pages[page + step].first.map { "Wave \($0.macWave + 1)" } : nil
    }

    // MARK: - Selection

    /// The task open on `page`: `focus` when it sits there, else where a swipe from `focus`
    /// lands, else the page's first task. So a neighbouring page peeking in mid-swipe already
    /// shows what the swipe will open.
    func selection(on page: Int, focus: String?) -> String? {
        guard pages.indices.contains(page) else { return nil }
        if let item = item(focus), item.wave == page, item.selectable { return item.id }
        return landing(from: focus, on: page)
    }

    /// A swipe follows a bright line: the first task on `page` (in page order) that `from`
    /// connects to on that side — what needs it going forward, what it waits on going back —
    /// else the page's first task.
    func landing(from: String?, on page: Int) -> String? {
        guard pages.indices.contains(page) else { return nil }
        let candidates = pages[page].filter(\.selectable)
        if let old = item(from), old.wave != page {
            let linked = Set(page > old.wave ? old.neededBy : old.dependsOn)
            if let hit = candidates.first(where: { linked.contains($0.id) }) { return hit.id }
        }
        return candidates.first?.id
    }

    /// A chip's task, and the page to swipe to for it.
    func hop(to id: String) -> Hop? { item(id).map { Hop(page: $0.wave, task: $0.id) } }

    // MARK: - Lines

    /// The lines crossing `page`'s left edge (each task's dependencies, one per edge, in page
    /// order then the Mac's order) and right edge (what needs each task). Only the open task's
    /// are lit; a line passing a page by, with no end on it, is not drawn.
    func lines(page: Int, selected: String?) -> (left: [Line], right: [Line]) {
        guard pages.indices.contains(page) else { return ([], []) }
        let items = pages[page]
        return (items.flatMap { item in item.dependsOn.map { Line(task: item.id, other: $0, lit: item.id == selected) } },
                items.flatMap { item in item.neededBy.map { Line(task: item.id, other: $0, lit: item.id == selected) } })
    }

    // MARK: - Words

    /// "P1 · task · in progress · held by PinkPelican", the open card's facts line. A task whose
    /// agent waits on you is "blocked" here, as on the Mac's cards.
    static func facts(_ item: Item) -> String {
        let status = item.task?.blocker != nil ? "blocked" : statusWord(item.status)
        return [item.task?.priority.map { "P\($0)" }, item.task?.type, status, item.task?.holder.map { "held by \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// `TaskSet.Status` in words; an unknown (newer) value reads as itself.
    static func statusWord(_ status: String?) -> String? {
        switch status {
        case nil: nil
        case "inProgress": "in progress"
        case "notReleased": "not released"
        case let other?: other
        }
    }

    /// What the plan does to the task, as the card's first badge.
    static func originBadge(_ item: Item) -> String {
        switch item.task?.origin {
        case nil, "existing": "Existing"
        case "followUp": "Follow-up"
        case "edit": "Edit"
        case "reopen": "Reopen"
        default: "New"
        }
    }

    /// A chip's words: the title, with the id a person knows the task by when it has one.
    func chipLabel(_ id: String) -> String {
        guard let item = item(id) else { return id }
        return item.shownID.map { "\(item.title) · \($0)" } ?? item.title
    }
}

/// Which presentation the review's tasks are in. The map is the default where the Mac sends it.
enum ReviewTaskView: String, CaseIterable, Identifiable {
    case map = "Map"
    case list = "List"
    var id: String { rawValue }
}
