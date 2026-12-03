import FleetKit
import Foundation

// What the wave map shows, decided here so a test can run it: the strip of wave chips and the
// header line over a page (`WaveMapStrip`), the rows on a page and their reasons (`WaveMapRows`,
// `WaveMapWords`), and the open task's card (`WaveMapCard`). The states are `ReleasedTaskState`'s,
// the words and glyphs every released screen shares; a plan still in review has no `index`, so
// it has no states and its rows and chips say nothing about them.

extension ReleasedTaskState {
    /// The order a wave's header line counts its states in, and its chip's progress row draws them:
    /// what is finished first, then what is moving, then what needs a person.
    static let summaryOrder: [ReleasedTaskState] = [.done, .running, .blocked, .gate, .ready, .waiting, .notReleased]

    /// "3 done", "1 gate", "2 gates", "4 not released".
    func count(_ n: Int) -> String {
        let word = word.lowercased()
        return self == .gate && n != 1 ? "\(n) gates" : "\(n) \(word)"
    }
}

// MARK: - The strip

/// The row of wave chips under the Map picker and the line over the page: one chip per page, each
/// with a tiny progress row of its tasks coloured by state.
struct WaveMapStrip: Equatable {
    struct Chip: Equatable, Identifiable {
        /// The map's page, and the planned wave it holds (1-based, as a person counts).
        let page: Int
        let wave: Int
        let total: Int
        /// Tasks per state; empty for a plan in review.
        let counts: [ReleasedTaskState: Int]
        /// The swarm is in this wave now.
        let isCurrent: Bool
        var id: Int { page }

        /// "Wave 3" on the chip that is shown, just "3" on the others.
        func label(selected: Bool) -> String { selected ? "Wave \(wave)" : "\(wave)" }

        /// One entry per task, grouped by state in `summaryOrder`, fewer than `cap` tasks drawn
        /// one each; more are shared out in proportion, a state present never dropping out.
        func segments(cap: Int = 10) -> [ReleasedTaskState] {
            let present = ReleasedTaskState.summaryOrder.filter { (counts[$0] ?? 0) > 0 }
            let sum = present.reduce(0) { $0 + (counts[$1] ?? 0) }
            guard sum > cap, cap >= present.count else {
                return present.flatMap { Array(repeating: $0, count: counts[$0] ?? 0) }
            }
            var share = present.map { max(1, (counts[$0] ?? 0) * cap / sum) }
            // Rounding down left some over; the biggest states have the most to spare.
            while share.reduce(0, +) < cap {
                let i = present.indices.max { (counts[present[$0]] ?? 0) - share[$0] < (counts[present[$1]] ?? 0) - share[$1] }!
                share[i] += 1
            }
            while share.reduce(0, +) > cap, let i = share.indices.filter({ share[$0] > 1 }).max(by: { share[$0] < share[$1] }) {
                share[i] -= 1
            }
            return zip(present, share).flatMap { Array(repeating: $0, count: $1) }
        }

        /// "Wave 3, 2 of 5 done, 1 blocked"; in review, "Wave 3, 4 tasks".
        var accessibilityLabel: String {
            var parts = ["Wave \(wave)"]
            if isCurrent { parts.append("current") }
            if counts.isEmpty {
                parts.append(total == 1 ? "1 task" : "\(total) tasks")
            } else {
                parts.append("\(counts[.done] ?? 0) of \(total) done")
                for state in [ReleasedTaskState.blocked, .gate, .running] where (counts[state] ?? 0) > 0 {
                    parts.append(state.count(counts[state] ?? 0))
                }
            }
            return parts.joined(separator: ", ")
        }
    }

    let map: ReviewWaveMap
    let chips: [Chip]
    /// The page a released plan opens on: the swarm's wave, else the first with work left. Page 0
    /// for a plan in review.
    let initialPage: Int

    /// `index` is nil for a plan in review. `currentWave` is the swarm's (1-based, `WireProjectETA`).
    init(map: ReviewWaveMap, index: ReleasedTaskIndex?, currentWave: Int?) {
        self.map = map
        var states: [[ReleasedTaskState]] = []
        chips = map.pages.indices.map { page in
            let items = map.pages[page].filter { !$0.isDropped }
            let each = index.map { index in items.compactMap { index.state($0.id) } } ?? []
            states.append(each)
            let wave = map.waveNumber(page: page) ?? page + 1
            return Chip(page: page, wave: wave, total: items.count, counts: each.reduce(into: [:]) { $0[$1, default: 0] += 1 },
                        isCurrent: index != nil && currentWave == wave)
        }
        if index == nil {
            initialPage = 0
        } else if let currentWave, let page = chips.firstIndex(where: { $0.wave >= currentWave }) {
            initialPage = page
        } else {
            initialPage = states.firstIndex { $0.contains { $0 != .done } } ?? 0
        }
    }

    /// "Wave 1 of 19 · 3 done · 1 running · 1 gate · ~18m": the wave, what its tasks are doing, and
    /// its span when the Mac sent one. A plan in review has no states: "Wave 2 of 3 · ~40m".
    func line(page: Int) -> String {
        guard chips.indices.contains(page) else { return "" }
        let counts = chips[page].counts
        guard !counts.isEmpty else { return map.title(page: page) }
        let words = ReleasedTaskState.summaryOrder.compactMap { state in counts[state].map { state.count($0) } }
        return ([map.waveLabel(page: page)] + words + [map.span(page: page)].compactMap { $0 }).joined(separator: " · ")
    }
}

// MARK: - Rows

/// One row of a wave's page.
enum WaveMapRow: Equatable, Identifiable {
    case task(ReviewWaveMap.Item, ReleasedTaskState?)
    /// The wave's finished tasks as one row, opened by a tap.
    case done(page: Int, items: [ReviewWaveMap.Item], expanded: Bool)

    var id: String {
        switch self {
        case .task(let item, _): item.id
        case .done(let page, _, _): "done-\(page)"
        }
    }
}

enum WaveMapRows {
    /// A page's rows. Released, most urgent first (`ReleasedTaskState.urgency`, the Mac's order
    /// within a state), with the finished tasks folded into one row where they would sort, open when
    /// `expandDone` or when the task open on the card is one of them. In review: the Mac's order.
    static func rows(_ map: ReviewWaveMap, page: Int, index: ReleasedTaskIndex?, expandDone: Bool, open: String?) -> [WaveMapRow] {
        guard map.pages.indices.contains(page) else { return [] }
        let items = map.pages[page]
        guard let index else { return items.map { .task($0, nil) } }
        let withState = items.map { ($0, index.state($0.id)) }
        let done = withState.filter { $0.1 == .done }.map(\.0)
        let rest = withState.enumerated().filter { $0.element.1 != .done }
            .sorted { ($0.element.1?.urgency ?? ReleasedTaskState.notReleased.urgency, $0.offset)
                < ($1.element.1?.urgency ?? ReleasedTaskState.notReleased.urgency, $1.offset) }
            .map(\.element)
        let before = rest.filter { ($0.1?.urgency ?? 9) < ReleasedTaskState.done.urgency }
        let after = rest.filter { ($0.1?.urgency ?? 9) > ReleasedTaskState.done.urgency }
        var rows: [WaveMapRow] = before.map { .task($0.0, $0.1) }
        if !done.isEmpty {
            let expanded = expandDone || done.contains { $0.id == open }
            rows.append(.done(page: page, items: done, expanded: expanded))
            if expanded { rows += done.map { .task($0, .done) } }
        }
        return rows + after.map { .task($0.0, $0.1) }
    }

    /// "3 done".
    static func doneTitle(_ items: [ReviewWaveMap.Item]) -> String { ReleasedTaskState.done.count(items.count) }

    /// The finished tasks' titles on one line.
    static func doneMeta(_ items: [ReviewWaveMap.Item]) -> String { items.map(\.title).joined(separator: ", ") }
}

// MARK: - Words

/// A row's second line: why the task is in the state it is in.
struct WaveMapDetail: Equatable {
    enum Tone: Equatable { case secondary, red, orange }
    let text: String
    let tone: Tone
}

enum WaveMapWords {
    /// "Running · QuietChapel · 22m of ~40m", "Waiting on 2", "Gate · outside the swarm · holds 61",
    /// "QuietChapel asked you". A done task says how long it took and never who held it. In review
    /// (`state` nil) only what is worth a word: drift, an existing task, the estimate.
    static func detail(_ item: ReviewWaveMap.Item, state: ReleasedTaskState?, index: ReleasedTaskIndex?,
                       receivedAt: Date, now: Date) -> WaveMapDetail? {
        let task = item.task
        guard let state else {
            let drifted = task?.drift?.kind == "drifted"
            let parts = [drifted ? "Drifted" : nil, item.isContext ? "Existing task" : nil, task.flatMap(estimate)].compactMap { $0 }
            return parts.isEmpty ? nil : WaveMapDetail(text: parts.joined(separator: " · "), tone: drifted ? .orange : .secondary)
        }
        switch state {
        case .blocked:
            return WaveMapDetail(text: task?.blocker.map { "\($0.agentName) asked you" } ?? "Blocked", tone: .red)
        case .gate:
            let holds = index?.holds(item.id) ?? 0
            return WaveMapDetail(text: (["Gate", "outside the swarm"] + (holds > 0 ? ["holds \(holds)"] : [])).joined(separator: " · "),
                                 tone: .orange)
        case .running:
            let run = task.flatMap { running($0, receivedAt: receivedAt, now: now) }
            return WaveMapDetail(text: (["Running", task?.holder, run?.text].compactMap { $0 }).joined(separator: " · "),
                                 tone: run?.overrun == true ? .orange : .secondary)
        case .ready:
            return WaveMapDetail(text: (["Ready", task.flatMap(estimate)].compactMap { $0 }).joined(separator: " · "), tone: .secondary)
        case .waiting:
            let open = index?.entry(item.id)?.dependsOn.filter { index?.state($0).map { $0 != .done } ?? false }.count ?? 0
            return WaveMapDetail(text: open > 0 ? "Waiting on \(open)" : "Waiting", tone: .secondary)
        case .done:
            return WaveMapDetail(text: (["Done", task?.actualMinutes.map { "\($0)m" }].compactMap { $0 }).joined(separator: " · "),
                                 tone: .secondary)
        case .notReleased:
            return WaveMapDetail(text: "Not released", tone: .secondary)
        }
    }

    /// "~25m" ("~?" for a stand-in); nil with no estimate.
    static func estimate(_ task: WireReviewTask) -> String? {
        task.estimateMinutes.map { (task.estimateIsFallback ?? false) ? "~?" : ETAFormat.duration(Double($0)) }
    }

    /// A running task's time: "22m of ~40m", or "22m" with no estimate. The minutes run on from
    /// when the review arrived, as the old badge counted them.
    static func running(_ task: WireReviewTask, receivedAt: Date, now: Date) -> (minutes: Int, text: String, overrun: Bool)? {
        guard let elapsed = task.elapsedMinutes else { return nil }
        let minutes = ETAFormat.wholeMinutes(Double(elapsed) + max(0, now.timeIntervalSince(receivedAt) / 60)) ?? elapsed
        let overrun = !(task.estimateIsFallback ?? false) && task.estimateMinutes.map { minutes > $0 } == true
        return (minutes, estimate(task).map { "\(minutes)m of \($0)" } ?? "\(minutes)m", overrun)
    }

    /// A row's words for VoiceOver: the title, then why, which names the state.
    static func spoken(_ item: ReviewWaveMap.Item, state: ReleasedTaskState?, detail: WaveMapDetail?) -> String {
        [item.title, detail?.text ?? state?.word].compactMap { $0 }.joined(separator: ", ")
    }
}

// MARK: - The open card

/// What the open task's card says: chips, description, and the tasks it waits on and unblocks.
struct WaveMapCard: Equatable {
    struct Chip: Equatable, Hashable {
        enum Kind: Hashable { case state(ReleasedTaskState), plain, id }
        let text: String
        let kind: Kind
    }

    /// Another task, named for a row that hops to it.
    struct Dependency: Equatable, Identifiable {
        let id: String
        let title: String
        let state: ReleasedTaskState?
        /// "Wave 2".
        let wave: String
    }

    let title: String
    let chips: [Chip]
    let description: String?
    /// "Waits on 2"; nil when it waits on nothing.
    let waitsHeader: String?
    let waitsOn: [Dependency]
    /// "Unblocks 3", or "Starts first · unblocks 2" when it waits on nothing; nil with nothing to say.
    let unblocksHeader: String?
    let unblocks: [Dependency]
    /// A gate says what holds it: "Outside the swarm. Holds 61 tasks until it lands."
    let gateNote: String?

    static func make(_ item: ReviewWaveMap.Item, in map: ReviewWaveMap, index: ReleasedTaskIndex?,
                     receivedAt: Date, now: Date) -> WaveMapCard {
        let state = index?.state(item.id)
        let task = item.task
        var chips: [Chip] = []
        if let state {
            var text = state.word
            switch state {
            case .done: if let actual = task?.actualMinutes { text += " · \(actual)m" }
            case .running: if let run = task.flatMap({ WaveMapWords.running($0, receivedAt: receivedAt, now: now) }) {
                text += " · \(run.minutes)m"
            }
            default: break
            }
            chips.append(Chip(text: text, kind: .state(state)))
        }
        if let estimate = task.flatMap(WaveMapWords.estimate) { chips.append(Chip(text: "est \(estimate)", kind: .plain)) }
        if let priority = task?.priority { chips.append(Chip(text: "P\(priority)", kind: .plain)) }
        chips.append(Chip(text: ReviewWaveMap.originChip(item), kind: .plain))
        chips += (task.map(ReviewLayout.badges) ?? []).map { Chip(text: $0, kind: .plain) }
        if let shown = item.shownID { chips.append(Chip(text: shown, kind: .id)) }

        func dependency(_ id: String) -> Dependency? {
            map.item(id).map { Dependency(id: $0.id, title: $0.title, state: index?.state($0.id), wave: "Wave \($0.macWave + 1)") }
        }
        let waits = item.waitsOn.compactMap(dependency)
        let unblocks = item.unblocks.compactMap(dependency)
        let unblocksHeader: String? = if waits.isEmpty {
            unblocks.isEmpty ? "Starts first · nothing waits on it" : "Starts first · unblocks \(unblocks.count)"
        } else {
            unblocks.isEmpty ? nil : "Unblocks \(unblocks.count)"
        }
        let holds = state == .gate ? index?.holds(item.id) ?? 0 : 0
        let description = task?.description.flatMap { $0.isEmpty ? nil : $0 }
        return WaveMapCard(title: item.title, chips: chips, description: description,
                           waitsHeader: waits.isEmpty ? nil : "Waits on \(waits.count)", waitsOn: waits,
                           unblocksHeader: unblocksHeader, unblocks: unblocks,
                           gateNote: state == .gate ? gateNote(holds: holds) : nil)
    }

    /// "Outside the swarm. Holds 61 tasks until it lands."
    static func gateNote(holds: Int) -> String {
        holds > 0 ? "Outside the swarm. Holds \(holds) \(holds == 1 ? "task" : "tasks") until it lands." : "Outside the swarm."
    }

    /// Whether three lines of the description may cut it short, so "More" is worth showing.
    static func needsMore(_ description: String) -> Bool { description.count > 150 || description.contains("\n") }
}
