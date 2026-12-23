import FleetKit
import Foundation
import SwiftUI

/// The tabs over a released plan's tasks. A plan in review has Plan | Map | List (`ReviewTaskView`).
/// Plan is the plan the tasks came from, so it stays readable while agents work from it.
enum ReleasedTab: String, CaseIterable, Identifiable {
    case now = "Now", plan = "Plan", map = "Map", list = "List"
    var id: String { rawValue }

    /// The tabs offered: Plan only when the Mac names a plan head, Map only when it sent the map.
    static func offered(hasPlan: Bool, hasMap: Bool) -> [ReleasedTab] {
        allCases.filter { ($0 != .plan || hasPlan) && ($0 != .map || hasMap) }
    }

    /// The tab drawn: the chosen one if offered, else List.
    static func shown(_ chosen: ReleasedTab, hasPlan: Bool, hasMap: Bool) -> ReleasedTab {
        offered(hasPlan: hasPlan, hasMap: hasMap).contains(chosen) ? chosen : .list
    }
}

/// The Now view of a released intake, as decisions a test can run: what needs you, what runs, what
/// is ready, what waits (and on what), what is done, and the words over them. Built from the
/// review (`ReleasedTaskIndex` does the state of each task) and the intake's `execution`.
struct ReleasedNowModel: Equatable {
    typealias Entry = ReleasedTaskIndex.Entry

    /// The intake's execution, as the pill says it.
    enum Pill: Equatable {
        case running, waiting, blocked, paused, done
        /// Its branch is on the way to main. Every task can be closed by then, and it is still not done.
        case landing(needsYou: Bool)

        var word: String {
            switch self {
            case .running: "Running"
            case .waiting: "Waiting"
            case .blocked: "Blocked"
            case .paused: "Paused"
            case .done: "Done"
            case .landing: "Landing"
            }
        }

        /// The vocabulary's colour for the state it names; Paused borrows the gate's amber, and so does a
        /// landing that waits on you. One that goes on by itself is neutral.
        var tint: Color {
            switch self {
            case .running: ReleasedTaskState.running.tint
            case .waiting: ReleasedTaskState.waiting.tint
            case .blocked: ReleasedTaskState.blocked.tint
            case .paused: ReleasedTaskState.gate.tint
            case .done: ReleasedTaskState.done.tint
            case .landing(let needsYou): needsYou ? ReleasedTaskState.gate.tint : .secondary
            }
        }
    }

    /// Waiting tasks that share what ultimately holds them.
    struct Group: Equatable, Identifiable {
        let id: String
        let title: String
        let tasks: [Entry]
    }

    /// One stretch of the progress bar.
    struct Segment: Equatable {
        let state: ReleasedTaskState
        let count: Int
    }

    let index: ReleasedTaskIndex
    let pill: Pill
    /// "Security S1" while the intake waits on something outside itself.
    let waitingOn: String?
    /// Blocked tasks: an agent waiting on you, or one the graph marks blocked.
    let needsYou: [Entry]
    let gates: [Entry]
    let running: [Entry]
    let ready: [Entry]
    let waiting: [Entry]
    let done: [Entry]
    /// "3 of 66 done"
    let progress: String
    let doneCount: Int
    let total: Int
    /// "ETA ~1h 15m", "ETA —"; nil once nothing is left.
    let eta: String?
    /// Why the Running section is empty, in words; nil when something runs or nothing is left.
    let nothingRunning: String?
    let waitingGroups: [Group]
    /// Done green, running blue, blocked red, gate orange, the rest grey (no count: no stretch).
    let segments: [Segment]

    init(review: WireReleaseReview, execution: String? = nil, waitingOn: String? = nil, landingNeedsYou: Bool? = nil, now: Date = Date()) {
        let index = ReleasedTaskIndex(review)
        self.index = index
        self.waitingOn = waitingOn
        needsYou = index.tasks(in: .blocked, includeContext: false)
        // An external gate is often only a context task: it counts, though it is not in the plan.
        gates = index.tasks(in: .gate)
        running = index.tasks(in: .running, includeContext: false)
        ready = index.tasks(in: .ready, includeContext: false)
        waiting = index.tasks(in: .waiting, includeContext: false)
        done = index.tasks(in: .done, includeContext: false)
        total = index.planCount
        doneCount = done.count
        progress = "\(doneCount) of \(total) done"

        // The flag goes with the word it came with: the review can be the older read of the two.
        let pill = execution == nil
            ? Self.pill(execution: review.execution, landingNeedsYou: review.landingNeedsYou, index: index)
            : Self.pill(execution: execution, landingNeedsYou: landingNeedsYou, index: index)
        self.pill = pill
        // A last wave lands with every task closed: nothing is left to estimate.
        eta = total > 0 && doneCount == total ? nil : Self.eta(review: review, pill: pill, now: now)

        let causeIsGate = gates.contains { index.holds($0.id) > 0 }
        let agentAsked = needsYou.contains { $0.task?.blocker != nil }
        nothingRunning = Self.nothingRunning(
            running: running.isEmpty, pill: pill, gate: causeIsGate, blocked: !needsYou.isEmpty, agentAsked: agentAsked,
            ready: !ready.isEmpty, waiting: !waiting.isEmpty)
        waitingGroups = Self.groups(waiting, index: index)
        segments = [
            Segment(state: .done, count: done.count), Segment(state: .running, count: running.count),
            Segment(state: .blocked, count: needsYou.count), Segment(state: .gate, count: index.count(.gate)),
            Segment(state: .waiting, count: total - done.count - running.count - needsYou.count - index.count(.gate)),
        ].filter { $0.count > 0 }
    }

    // MARK: - Words

    /// The Mac's `execution` when it sent one; else what the tasks say.
    static func pill(execution: String?, landingNeedsYou: Bool? = nil, index: ReleasedTaskIndex) -> Pill {
        switch execution {
        case "executing", "starting": return .running
        case "waiting": return .waiting
        case "blocked", "waitingOnYou", "stalled", "unstaffed": return .blocked
        case "paused": return .paused
        case "completed": return .done
        case "landing": return .landing(needsYou: landingNeedsYou == true)
        default: break
        }
        if index.count(.blocked) > 0 { return .blocked }
        if index.count(.running) > 0 { return .running }
        // A word this build does not know is not `completed`, whatever its tasks say.
        if index.planCount > 0, index.count(.done) == index.planCount { return execution == nil ? .done : .running }
        return .waiting
    }

    /// "ETA ~1h 15m" counting down from the Mac's `etaAt`; "ETA —" while it has none; nil once done.
    static func eta(review: WireReleaseReview, pill: Pill, now: Date) -> String? {
        pill == .done ? nil : ReleasedProgressModel(review: review, now: now)?.eta ?? "ETA —"
    }

    private static func nothingRunning(running: Bool, pill: Pill, gate: Bool, blocked: Bool, agentAsked: Bool,
                                       ready: Bool, waiting: Bool) -> String? {
        guard running, pill != .done else { return nil }
        if pill == .paused { return "Nothing running: the swarm is paused." }
        let reply = agentAsked ? "your reply" : "the blocked task above"
        switch (gate, blocked) {
        case (true, true): return "Nothing running: the rest waits on the gate above and \(reply)."
        case (true, false): return "Nothing running: the rest waits on the gate above."
        case (false, true): return "Nothing running: the rest waits on \(reply)."
        case (false, false):
            if ready { return "Nothing running yet: ready tasks start next." }
            return waiting ? "Nothing running: what is left waits on earlier tasks." : nil
        }
    }

    /// The intake LCD's word. Release only ends planning, so a released intake says what its
    /// tasks are doing (`execution`), never the planning tape's last position ("REVIEW"); from a Mac
    /// that sent none, only that it is released. nil in any other state: the tape's own word stands.
    static func lcdWord(state: String, execution: String?, waitingOn: String?, landingNeedsYou: Bool? = nil) -> String? {
        guard state == "released" || state == "partiallyReleased" else { return nil }
        guard let word = WireIntakeSummary.executionWord(execution)?.uppercased() else {
            return state == "released" ? "RELEASED" : "PARTLY RELEASED"
        }
        switch execution {
        case "waiting": return waitingOn.map { "WAITING ON \($0.uppercased())" } ?? word
        // These lack a word that already says whose move it is.
        case "blocked": return "\(word) · YOUR TURN"
        case "landing": return landingNeedsYou == true ? "\(word) · YOUR TURN" : word
        default: return word
        }
    }

    /// Now is where a released intake opens; a plan in review has the map (or the list, with no map).
    static func defaultTab(state: String) -> ReleasedTab {
        state == "released" || state == "partiallyReleased" ? .now : .map
    }

    // MARK: - Waiting, grouped

    /// Waiting tasks under what holds them: the one unfinished task that is not itself waiting that
    /// they all trace back to (a gate, a blocked task, one running or ready). A task with several
    /// such causes goes under "Several tasks". Biggest group first; wave order within one.
    static func groups(_ waiting: [Entry], index: ReleasedTaskIndex) -> [Group] {
        guard !waiting.isEmpty else { return [] }
        var memo: [String: Set<String>] = [:]
        func causes(_ id: String, visiting: inout Set<String>) -> Set<String> {
            if let hit = memo[id] { return hit }
            guard visiting.insert(id).inserted, let entry = index.entry(id) else { return [] }
            var out = Set<String>()
            for dep in entry.dependsOn {
                guard let state = index.state(dep), state != .done else { continue }
                if state == .waiting { out.formUnion(causes(dep, visiting: &visiting)) } else { out.insert(dep) }
            }
            visiting.remove(id)
            memo[id] = out
            return out
        }
        var byCause: [String: [Entry]] = [:]
        var order: [String] = []
        var several: [Entry] = []
        for entry in waiting {
            var visiting = Set<String>()
            let found = causes(entry.id, visiting: &visiting)
            guard found.count == 1, let cause = found.first else { several.append(entry); continue }
            if byCause[cause] == nil { order.append(cause) }
            byCause[cause, default: []].append(entry)
        }
        var groups = order.compactMap { cause -> Group? in
            guard let tasks = byCause[cause], let holder = index.entry(cause) else { return nil }
            return Group(id: cause, title: "Waiting on \(holder.title) · \(tasks.count)", tasks: tasks)
        }
        .sorted { $0.tasks.count > $1.tasks.count }
        if !several.isEmpty {
            // A lone group under no named cause reads as plain Waiting.
            groups.append(Group(id: "several", title: groups.isEmpty ? "Waiting · \(several.count)" : "Waiting on several tasks · \(several.count)",
                                tasks: several))
        }
        return groups
    }
}
