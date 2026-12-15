import CryptoKit
import Foundation
import IntakeKit
import OSLog

/// Which open tasks must wait because a closed prerequisite's code is not in their checkout yet. `br`
/// calls a task ready once its prerequisites are closed, and one closed on another branch arrives later.
///
/// The commit at which each task was closed is kept in `<root>/closes/<16 hex of SHA-256(project)>.json`,
/// `{"v":1,"closes":{<task>:{"commit":…,"lane":…,"at":…}}}`. The file exists from the project's first
/// branch lane on. Without it nothing is recorded or asked, since all the work is in one checkout.
@MainActor
final class LaneVisibility {
    /// The `v` this build writes and understands.
    static let fileVersion = 1
    /// How long a record stays after nothing open depends on its task. See `hidden`.
    static let keepFor: TimeInterval = 30 * 86_400
    /// How many commits git is asked about at once.
    private static let batch = 4
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "lanes")

    private struct Close: Codable {
        /// Nil until git has said it.
        var commit: String?
        var lane: String
        var at: Date
        /// Where to read the commit; nil once it is known.
        var checkout: String?
    }
    private struct File: Codable { var v: Int; var closes: [String: Close] }
    private struct Version: Decodable { var v: Int }
    private struct TaskKey: Hashable { var project: String; var task: String }
    private struct Question: Hashable { var checkout: String; var tip: String; var commit: String }

    private let directory: URL
    private let git: LandingGit
    private let now: () -> Date

    /// Project → its closes, for the projects that have had a branch lane.
    private var closes: [String: [String: Close]] = [:]
    /// Closes whose commit git is being asked for. The number tells a read from a later one of the same task.
    private var reading: [TaskKey: (number: Int, read: Task<Void, Never>)] = [:]
    private var reads = 0

    /// Checkout → the commits seen in it. They do not leave it again.
    private var arrived: [String: Set<String>] = [:]
    /// Checkout → the commits that are not in it while it is at `tip`.
    private var missing: [String: (tip: String, commits: Set<String>)] = [:]
    /// What git is being asked now, so that a second pass waits for the same answer.
    private var asking: [Question: Task<Bool?, Never>] = [:]
    private var tips: [String: Task<String?, Never>] = [:]

    init(root: URL, git: LandingGit, now: @escaping () -> Date = Date.init) {
        directory = root.appendingPathComponent("closes", isDirectory: true)
        self.git = git
        self.now = now
    }

    // MARK: Closes

    /// Call it before the project's first branch lane is made: a task that main closes after the branch
    /// was cut is missing from the branch.
    func laneStarted(project: String) {
        let project = SwarmService.key(project)
        guard load(project) == nil else { return }
        closes[project] = [:]
        save(project)
    }

    /// Records the tip of `checkout` as the task's closing commit. Returns before git has answered, and
    /// `hidden` waits for the answer where a task needs it.
    func noteClose(_ task: String, project: String, lane: String, checkout: String) async {
        let project = SwarmService.key(project)
        if lane != LockHolder.mainLane { laneStarted(project: project) }
        guard load(project) != nil else { return }
        // Saved without its commit first: an app that quits now must still hold what depends on it.
        closes[project]?[task] = Close(commit: nil, lane: lane, at: now(), checkout: checkout)
        save(project)
        read(TaskKey(project: project, task: task))
    }

    func noteReopened(_ task: String, project: String) {
        let project = SwarmService.key(project)
        reading[TaskKey(project: project, task: task)] = nil
        guard load(project)?[task] != nil else { return }
        closes[project]?[task] = nil
        save(project)
    }

    /// Whether the task's close is recorded. The reconciler records only a close that no swarm did: main's
    /// tip in place of a lane's would say that the code is in main.
    func isNoted(_ task: String, project: String) -> Bool { load(SwarmService.key(project))?[task] != nil }

    /// Waits until git has answered for every close noted so far.
    func settle() async {
        while let running = reading.values.first { await running.read.value }
    }

    /// Asks git for the closing commit, unless it is being asked. When git cannot answer, the record stays
    /// without one, and the next pass that needs it asks again: a later tip has the same code and more.
    @discardableResult
    private func read(_ key: TaskKey, again: Bool = false) -> Task<Void, Never>? {
        if again, let running = reading[key] { return running.read }
        guard let close = closes[key.project]?[key.task], close.commit == nil, let checkout = close.checkout else { return nil }
        reads += 1
        let number = reads
        let read = Task {
            // A lane's folder is removed only once main has its work.
            let gone = !FileManager.default.fileExists(atPath: checkout)
            let tip = await git.tip("HEAD", in: gone ? key.project : checkout)
            // Reopened, or closed again, in the meantime.
            guard reading[key]?.number == number else { return }
            reading[key] = nil
            guard let tip else { return }
            closes[key.project]?[key.task]?.commit = tip
            closes[key.project]?[key.task]?.checkout = nil
            save(key.project)
        }
        reading[key] = (number, read)
        return read
    }

    // MARK: The answer

    /// Open task → the closed prerequisite whose code is not in this checkout yet.
    ///
    /// Git is asked only about the prerequisites of tasks that could be claimed, and never again about a
    /// commit that has arrived, or about a missing one while the checkout stays where it is.
    ///
    /// A pass over the main checkout also forgets records, so that the file does not grow for ever. A task
    /// can be given a new prerequisite at any time, and one without a record holds nothing. So a record goes
    /// only when nothing open depends on it, main has its code, which every later lane then starts with, and
    /// it is older than `keepFor`, which gives the lanes of today time to take main in.
    func hidden(project: String, checkout: String, graph: GraphSnapshot) async -> [String: HiddenCode] {
        let project = SwarmService.key(project)
        let isMain = CheckoutPath.real(checkout) == CheckoutPath.real(project)
        if !isMain { laneStarted(project: project) }
        guard let known = load(project), !known.isEmpty else { return [:] }

        var needed = Set<String>()
        var waiting: [String: [String]] = [:]
        for edge in graph.edges where known[edge.dependency] != nil {
            guard let task = graph.beads[edge.dependent], !IntakeDisplayStatus.isClosed(task.status) else { continue }
            needed.insert(edge.dependency)
            // A record says that the prerequisite is closed, even when the graph was read before that.
            // A deleted one holds nothing.
            guard task.status == "open", !TaskGate.isGate(task),
                  let prerequisite = graph.beads[edge.dependency], prerequisite.status != "tombstone" else { continue }
            waiting[task.id, default: []].append(prerequisite.id)
        }
        let prerequisites = Set(waiting.values.joined())
        let unread = prerequisites.filter { known[$0]?.commit == nil }.map { read(TaskKey(project: project, task: $0), again: true) }
        for read in unread { await read?.value }

        let oldest = now().addingTimeInterval(-Self.keepFor)
        let spare = isMain ? known.filter { !needed.contains($0.key) && $0.value.at < oldest }.compactMapValues(\.commit) : [:]
        let answers = await present(Set(prerequisites.compactMap { closes[project]?[$0]?.commit }).union(spare.values), in: checkout)
        forget(spare.filter { answers[$0.value] == true }, project: project)

        return waiting.compactMapValues { prerequisites in
            prerequisites.compactMap { id -> HiddenCode? in
                // Reopened while git was asked: the graph holds the task then.
                guard let close = closes[project]?[id] else { return nil }
                let there = close.commit.flatMap { answers[$0] }
                return there == true ? nil : HiddenCode(prerequisite: id, unsure: there == nil)
            }
            .min { ($0.unsure ? 1 : 0, $0.prerequisite) < ($1.unsure ? 1 : 0, $1.prerequisite) }
        }
    }

    private func forget(_ spare: [String: String], project: String) {
        // Not one that was closed again while git was asked.
        let old = spare.filter { closes[project]?[$0.key]?.commit == $0.value }
        guard !old.isEmpty else { return }
        for task in old.keys { closes[project]?[task] = nil }
        save(project)
    }

    /// Commit → whether it is in `checkout`. One that git could not answer for is left out.
    private func present(_ commits: Set<String>, in checkout: String) async -> [String: Bool] {
        var answers: [String: Bool] = [:]
        var open: [String] = []
        for commit in commits {
            if arrived[checkout]?.contains(commit) == true { answers[commit] = true } else { open.append(commit) }
        }
        guard !open.isEmpty, let tip = await tip(of: checkout) else { return answers }
        for start in stride(from: 0, to: open.count, by: Self.batch) {
            let asked = open[start..<min(start + Self.batch, open.count)].map { ($0, ask($0, at: tip, in: checkout)) }
            for (commit, answer) in asked { answers[commit] = await answer.value }
        }
        return answers
    }

    private func ask(_ commit: String, at tip: String, in checkout: String) -> Task<Bool?, Never> {
        if arrived[checkout]?.contains(commit) == true { return Task { true } }
        if let seen = missing[checkout], seen.tip == tip, seen.commits.contains(commit) { return Task { false } }
        let question = Question(checkout: checkout, tip: tip, commit: commit)
        if let running = asking[question] { return running }
        let answer = Task { () -> Bool? in
            let there = await git.contains(commit, in: tip, checkout: checkout)
            asking[question] = nil
            if there == true { arrived[checkout, default: []].insert(commit) }
            if there == false {
                if missing[checkout]?.tip != tip { missing[checkout] = (tip, []) }
                missing[checkout]?.commits.insert(commit)
            }
            return there
        }
        asking[question] = answer
        return answer
    }

    private func tip(of checkout: String) async -> String? {
        if let running = tips[checkout] { return await running.value }
        let answer = Task { () -> String? in
            let tip = await git.tip("HEAD", in: checkout)
            tips[checkout] = nil
            return tip
        }
        tips[checkout] = answer
        return await answer.value
    }

    // MARK: The file

    private func url(_ project: String) -> URL {
        let digest = SHA256.hash(data: Data(project.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(digest).json")
    }

    /// The project's closes, or nil when it has never had a branch lane. A file that does not decode, or
    /// that a newer build wrote, is moved aside: the next save would overwrite the only copy.
    private func load(_ project: String) -> [String: Close]? {
        if let known = closes[project] { return known }
        let url = url(project)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = (try? Data(contentsOf: url)) ?? Data()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let version = try? decoder.decode(Version.self, from: data), version.v > Self.fileVersion {
            moveAside(url, as: "v\(version.v)", reason: "was written by a newer Flight Deck (v\(version.v))")
            closes[project] = [:]
        } else if let file = try? decoder.decode(File.self, from: data) {
            closes[project] = file.closes
        } else {
            moveAside(url, as: "corrupt", reason: "did not decode")
            closes[project] = [:]
        }
        return closes[project]
    }

    private func save(_ project: String) {
        guard let closes = closes[project] else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(File(v: Self.fileVersion, closes: closes)).write(to: url(project), options: .atomic)
        } catch {
            Self.logger.error("could not save closes: \(String(describing: error), privacy: .public)")
        }
    }

    private func moveAside(_ url: URL, as tag: String, reason: String) {
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).\(tag)-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public); moved to \(aside.lastPathComponent, privacy: .public)")
        } catch {
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public) and could not be moved aside: \(String(describing: error), privacy: .public)")
        }
    }
}
