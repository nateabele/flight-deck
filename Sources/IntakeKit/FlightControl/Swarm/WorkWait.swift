import Foundation

/// What a swarm agent that stopped is waiting to see finished, kept with the agent so a relaunch
/// misses nothing that landed meanwhile. Pure: `BlockedAgentWaker` reads br and types the wake.
///
/// An agent stops in one of two ways. `WAITING:` is for other work: the agent is woken when a task
/// it named, or one its own task depends on, closes, and is asked to look again now and then, since
/// what it waits for may be no task at all. `BLOCKED:` is for a person: only a dependency closing
/// wakes it. Before this, nothing woke either, and an agent sat for 8 h 46 min after the merge it
/// waited for had landed (2026-12-16).
public struct WorkWait: Codable, Equatable, Sendable {
    /// The agent's own task. Another task starts another wait.
    public var task: String
    /// Tasks it waits for that br last showed not closed.
    public var open: [String] = []
    /// Tasks that closed, which the agent has not started a turn on yet.
    public var landed: [String] = []
    /// Tasks it was woken for. Not again, unless they reopen.
    public var told: [String] = []
    /// When it stopped, or was last asked to look again.
    public var since: Date
    public var rechecks = 0

    public init(task: String, since: Date) { self.task = task; self.since = since }

    /// The waits before each "look again", the last one repeated. Each costs a turn, so they grow.
    public static let recheckWaits: [TimeInterval] = [900, 1_800, 3_600, 7_200, 14_400]

    public enum Wake: Equatable, Sendable {
        case landed([String])
        case lookAgain
    }

    /// Whom the agent waits for, and the tasks it waits on.
    public struct Reading: Equatable, Sendable {
        /// `WAITING:`, not `BLOCKED:`.
        public var isForWork: Bool
        /// The task ids its line names.
        public var named: Set<String>
        /// What its own task depends on.
        public var dependencies: Set<String>
        public init(isForWork: Bool, named: Set<String>, dependencies: Set<String>) {
            self.isForWork = isForWork; self.named = named; self.dependencies = dependencies
        }
    }

    /// One look. `statuses` is every task br knows; a task it does not know is not waited for.
    public mutating func step(_ reading: Reading, statuses: [String: String], now: Date) -> Wake? {
        let wanted = reading.named.union(reading.dependencies).subtracting([task])
        for id in wanted.sorted() {
            guard let status = statuses[id] else { continue }
            if status != "closed" {
                told.removeAll { $0 == id }
                landed.removeAll { $0 == id }
                if !open.contains(id) { open.append(id) }
            } else if open.contains(id) || (reading.isForWork && reading.named.contains(id)) {
                // Named and closed at the first look: it landed while the agent was writing.
                open.removeAll { $0 == id }
                if !told.contains(id), !landed.contains(id) { landed.append(id) }
            }
        }
        open.removeAll { !wanted.contains($0) }
        if !landed.isEmpty { return .landed(landed) }
        let wait = Self.recheckWaits[min(rechecks, Self.recheckWaits.count - 1)]
        return reading.isForWork && now.timeIntervalSince(since) >= wait ? .lookAgain : nil
    }

    /// The agent was asked to look again.
    public mutating func lookedAgain(now: Date) { rechecks += 1; since = now }

    /// The agent started a turn: whatever landed, it has been told. Its waits start afresh when
    /// something did.
    public mutating func turnStarted(now: Date) {
        if !landed.isEmpty { told += landed; landed = []; rechecks = 0 }
        since = now
    }

    /// The task ids in what the agent wrote: the words br knows as tasks.
    public static func tasks(in text: String, known: Set<String>) -> Set<String> {
        let inID = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return Set(text.components(separatedBy: inID.inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-_.")) }
            .filter(known.contains))
    }

    /// What is typed at the agent.
    public static func text(_ wake: Wake, task: String, isForWork: Bool) -> String {
        let word = isForWork ? "WAITING:" : "BLOCKED:"
        switch wake {
        case .landed(let tasks):
            let what = tasks.count == 1 ? "\(tasks[0]) has closed" : "\(tasks.joined(separator: ", ")) have closed"
            return "Flight Deck: \(what). You stopped on task \(task) with a \(word) line. Check whether you can go on now. "
                + "If you can, carry on. If not, write your \(word) line again."
        case .lookAgain:
            return "Flight Deck: you stopped on task \(task) to wait for other work. Check whether it has landed. "
                + "If it has, carry on. If not, write your WAITING: line again."
        }
    }
}
