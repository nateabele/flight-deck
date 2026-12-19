import Foundation
import IntakeKit

/// For each project with a branch lane, which tasks wait for code that is closed and not in their checkout
/// yet (`LaneVisibility`). The reconciler asks in each pass, before it plans. A project with no lane costs
/// no git call and no file here, only a note of which of its tasks are closed.
@MainActor
final class LaneCode {
    /// What was found for one read of the task graph.
    struct Reading: Equatable {
        var graph: GraphSnapshot
        /// As `ReconcilePlanner.plan` wants it.
        var hidden: [UUID: [String: HiddenCode]]
        /// The checkout each of those is about. One that has changed since says nothing.
        var checkouts: [UUID: String]
    }

    enum Answer { case noLane, reading(Reading)
        /// Git is still at work on it. `onLate` follows.
        case late }

    struct Question {
        /// `SwarmService.key`.
        var project: String
        var graph: GraphSnapshot
        var intakes: [ReleasedIntakeRef]
    }

    /// An answer that was `late` is there now.
    var onLate: (() -> Void)?

    private let visibility: LaneVisibility
    private let swarms: (String) -> [SwarmRecord]
    private let exists: (String) -> Bool
    /// How long a pass waits for git. The other projects wait with it.
    private let patience: Duration

    /// Project → its closed tasks in the last graph that was looked at.
    private var closed: [String: Set<String>] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    /// The projects whose answer somebody was told to wait for.
    private var late: Set<String> = []
    private var done: [String: Reading] = [:]

    init(visibility: LaneVisibility, swarms: @escaping (String) -> [SwarmRecord], patience: Duration = .seconds(2),
         exists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        self.visibility = visibility; self.swarms = swarms; self.patience = patience; self.exists = exists
    }

    /// The answers for one pass. The questions are asked at the same time, so that a git that hangs holds up
    /// its own project only, and one pass for at most `patience`: the next do not wait for it again.
    func answers(to questions: [Question]) async -> [String: Answer] {
        var answers: [String: Answer] = [:]
        let wereLate = late
        for question in questions {
            let project = question.project
            guard swarms(project).contains(where: \.keepsLane) else {
                closed[project] = Self.closed(in: question.graph)
                done[project] = nil
                answers[project] = .noLane
                continue
            }
            if running[project] == nil, done[project] == nil { start(question) }
        }
        let deadline = ContinuousClock.now + patience
        for question in questions where answers[question.project] == nil {
            let project = question.project
            if done[project] == nil, !wereLate.contains(project), let running = running[project] { await Self.wait(for: running, until: deadline) }
            guard let reading = done.removeValue(forKey: project) else {
                late.insert(project)
                answers[project] = .late
                continue
            }
            answers[project] = .reading(reading)
            // It came late, and the graph has moved on.
            if reading.graph != question.graph {
                start(question)
                late.insert(project)
            }
        }
        return answers
    }

    /// Waits for what git is still asked.
    func settle() async {
        while let next = running.values.first { await next.value }
        await visibility.settle()
    }

    private func start(_ question: Question) {
        running[question.project] = Task { [weak self] in
            guard let self else { return }
            done[question.project] = await read(question)
            running[question.project] = nil
            if late.remove(question.project) != nil { onLate?() }
        }
    }

    static func wait(for task: Task<Void, Never>, until deadline: ContinuousClock.Instant) async {
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let waiter = Task { await task.value; end.yield() }
        let timer = Task { try? await Task.sleep(until: deadline, clock: .continuous); end.yield() }
        defer { waiter.cancel(); timer.cancel() }
        for await _ in ends { return }
    }

    private static func closed(in graph: GraphSnapshot) -> Set<String> {
        Set(graph.beads.values.lazy.filter { $0.status == "closed" }.map(\.id))
    }

    /// Of the closed `tasks`, those whose code is not in the swarm's checkout yet (`LaneVisibility.absent`).
    func absent(_ tasks: Set<String>, in swarm: SwarmRecord) async -> Set<String> {
        await visibility.absent(tasks, project: swarm.project, checkout: Self.checkout(of: swarm))
    }

    /// An agent of `swarm` closed the task. Said again although it may be recorded: a reopening between two
    /// reads of the graph is not seen, and the code of the second close is what counts.
    func noteClose(_ task: String, by swarm: SwarmRecord) async {
        await visibility.noteClose(task, project: swarm.project, lane: swarm.lockLane, checkout: swarm.checkout)
    }

    // MARK: One project

    /// Closes first: a task whose close is not recorded holds nothing.
    private func read(_ question: Question) async -> Reading {
        await recordCloses(question)
        var reading = Reading(graph: question.graph, hidden: [:], checkouts: checkouts(question))
        var found: [String: [String: HiddenCode]] = [:]
        for checkout in Set(reading.checkouts.values).sorted() {
            found[checkout] = await visibility.hidden(project: question.project, checkout: checkout, graph: question.graph)
        }
        reading.hidden = reading.checkouts.compactMapValues { found[$0] }.filter { !$0.value.isEmpty }
        return reading
    }

    /// Records the closes that no swarm confirmed: the tab was closed first, the swarm had been stopped and
    /// its agent went on, or a person closed the task.
    private func recordCloses(_ question: Question) async {
        let project = question.project, graph = question.graph
        let now = Self.closed(in: graph), before = closed[project]
        closed[project] = now
        let reopened = before.map { $0.subtracting(now) }
            // The first look since the app started: what was recorded may have been reopened meanwhile.
            ?? Set(graph.beads.keys.filter { !now.contains($0) && visibility.isNoted($0, project: project) })
        for task in reopened { visibility.noteReopened(task, project: project) }

        let new: Set<String>
        if let before {
            new = now.subtracting(before)
        } else {
            // With no earlier graph, only what an open task waits for matters.
            new = Set(graph.edges.lazy.filter { edge in
                now.contains(edge.dependency)
                    && graph.beads[edge.dependent].map { !IntakeDisplayStatus.isClosed($0.status) } ?? false
            }.map(\.dependency))
        }
        let missing = new.filter { !visibility.isNoted($0, project: project) }.sorted()
        guard !missing.isEmpty else { return }
        let swarms = swarms(project), owners = SwarmMembership.owners(question.intakes, graph: graph)
        for task in missing {
            let swarm = Self.swarm(closing: task, owner: owners[task], swarms)
            await visibility.noteClose(task, project: project, lane: swarm?.lockLane ?? LockHolder.mainLane,
                                       checkout: swarm?.checkout ?? project)
        }
    }

    /// The swarm in whose checkout a task was most likely done: that of the agent that held it last, else
    /// that of the intake that owns it.
    static func swarm(closing task: String, owner: UUID?, _ swarms: [SwarmRecord]) -> SwarmRecord? {
        let holders = swarms.flatMap { swarm in
            swarm.agents.filter { $0.task == task || $0.lastTask == task }.map { (swarm: swarm, since: $0.stateSince) }
        }
        return holders.max { $0.since < $1.since }?.swarm ?? owner.flatMap { owner in newest(of: owner, swarms) }
    }

    /// An intake's live swarm, else the newest of its stopped ones.
    private static func newest(of intake: UUID, _ swarms: [SwarmRecord]) -> SwarmRecord? {
        let own = swarms.filter { $0.intake == intake }
        return own.last { $0.state != .stopped } ?? own.last
    }

    /// Which checkout each swarm's tasks need their code in, by the keys that the planner uses.
    private func checkouts(_ question: Question) -> [UUID: String] {
        let swarms = swarms(question.project)
        var checkouts: [UUID: String] = [:]
        for swarm in swarms where swarm.state != .stopped {
            let checkout = Self.checkout(of: swarm)
            // Its folder was deleted, and is made again soon. Until then it is as with a stopped one, below.
            if checkout == swarm.project || exists(checkout) { checkouts[swarm.id] = checkout }
        }
        for intake in question.intakes {
            guard let swarm = Self.newest(of: intake.id, swarms) else { checkouts[intake.id] = question.project; continue }
            guard swarm.state == .stopped else { continue }
            if swarm.laneRef == nil {
                checkouts[swarm.id] = question.project
            } else if exists(swarm.checkout) {
                checkouts[swarm.id] = swarm.checkout
            } else if !swarm.isLaneMade {
                checkouts[swarm.id] = question.project
            }
            // Else somebody deleted the folder. A launch makes it again from its branch (`LaneKeeper.choose`),
            // and until then nothing can say what is in it. Asked about main, its own tasks would wait for
            // its own code, and no launch would come.
        }
        return checkouts
    }

    /// A worktree that is not made yet starts with what main has now.
    static func checkout(of swarm: SwarmRecord) -> String { swarm.hasWorktree ? swarm.checkout : swarm.project }
}

extension SwarmRecord {
    /// Its lane as the file locks and the recorded closes name it.
    var lockLane: String { laneRef?.branch ?? LockHolder.mainLane }
}
