import CryptoKit
import Foundation
import IntakeKit
import OSLog

/// Which open tasks must wait because a closed prerequisite's code is not in their checkout yet. `br`
/// calls a task ready once its prerequisites are closed, and one closed on another branch arrives later.
///
/// The commit at which each task was closed is kept in `<root>/closes/<16 hex of SHA-256(project)>.json`,
/// `{"v":1,"closes":{<task>:{"commit":…,"lane":…,"at":…,"checkout":…}}}`. The file exists from the project's
/// first branch lane on. Without it nothing is recorded or asked, since all the work is in one checkout.
@MainActor
final class LaneVisibility {
    /// The `v` this build writes and understands.
    static let fileVersion = 1
    /// How long a record stays after nothing open depends on its task. See `hidden`.
    static let keepFor: TimeInterval = 30 * 86_400
    /// How long one call of `hidden` may take.
    nonisolated static let patience: TimeInterval = 10
    /// How many commits git is asked about at once.
    private static let batch = 4
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "lanes")

    private struct Close: Codable {
        /// Nil until git has said it.
        var commit: String?
        /// `LockHolder.mainLane`, or the lane's branch.
        var lane: String
        var at: Date
        /// Where it was closed.
        var checkout: String?
        /// The branch that the checkout was on, which need not be the one it is on now, nor the lane's.
        var branch: String?

        var source: Source? {
            commit.map { Source(commit: $0, branch: (branch ?? (lane == LockHolder.mainLane ? nil : lane)).map { "refs/heads/" + $0 }) }
        }
    }
    private struct File: Codable { var v: Int; var closes: [String: Close] }
    private struct Version: Decodable { var v: Int }
    private struct TaskKey: Hashable { var project: String; var task: String }

    /// A closing commit and the branch it was made on, as a full ref.
    private struct Source: Hashable { var commit: String; var branch: String? }
    /// A checkout as one pass sees it.
    private struct Place { var project: String; var checkout: String; var tip: String; var branches: [String: String] }
    private struct Question: Hashable { var checkout: String; var tip: String; var source: Source; var branchTip: String? }
    /// A branch that has a commit, and where the branch was then.
    private struct Home { var branch: String; var tip: String }

    private let directory: URL
    private let git: LandingGit
    private let branchGit: BranchGit
    private let now: () -> Date
    private let limit: TimeInterval

    /// Project → its closes, for the projects that have had a branch lane.
    private var closes: [String: [String: Close]] = [:]
    /// Project → what changed since its file could not be read, nil for a reopened task. Nothing is saved
    /// until it can: that would replace the only copy of the rest.
    private var unsaved: [String: [String: Close?]] = [:]
    /// Closes whose commit git is being asked for. The number tells a read from a later one of the same task.
    private var reading: [TaskKey: (number: Int, read: Task<Bool?, Never>)] = [:]
    private var reads = 0

    /// Checkout → the commits nothing waits for there any more: seen in it, or on no branch at all.
    private var arrived: [String: Set<String>] = [:]
    /// Checkout → what is not in it while it is at `tip` and the commit's branch is where it was.
    private var missing: [String: (tip: String, homes: [Source: Home])] = [:]
    /// What git is being asked now, so that a second pass waits for the same answer.
    private var asking: [Question: Task<Bool?, Never>] = [:]
    private var tips: [String: Task<String?, Never>] = [:]
    private var listings: [String: Task<[String: String]?, Never>] = [:]

    init(root: URL, git: LandingGit, now: @escaping () -> Date = Date.init,
         branchGit: BranchGit = BranchGit(), limit: TimeInterval = LaneVisibility.patience) {
        directory = root.appendingPathComponent("closes", isDirectory: true)
        self.git = git
        self.now = now
        self.branchGit = branchGit
        self.limit = limit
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
        set(Close(commit: nil, lane: lane, at: now(), checkout: Self.real(checkout)), for: task, in: project)
        save(project)
        read(TaskKey(project: project, task: task))
    }

    func noteReopened(_ task: String, project: String) {
        let project = SwarmService.key(project)
        reading[TaskKey(project: project, task: task)] = nil
        guard let known = load(project), known[task] != nil || unsaved[project] != nil else { return }
        set(nil, for: task, in: project)
        save(project)
    }

    /// Whether the task's close is recorded. The reconciler records only a close that no swarm did: main's
    /// tip in place of a lane's would say that the code is in main.
    func isNoted(_ task: String, project: String) -> Bool { load(SwarmService.key(project))?[task] != nil }

    /// A task's closing commit, and where it was closed.
    struct Closed: Equatable {
        var task: String
        var commit: String
        /// `LockHolder.mainLane`, or the lane's branch.
        var lane: String
        var at: Date
    }

    /// The closes whose commit is known, oldest first. From memory once the project was read.
    func closed(project: String) -> [Closed] {
        (load(SwarmService.key(project)) ?? [:]).compactMap { task, close in
            close.commit.map { Closed(task: task, commit: $0, lane: close.lane, at: close.at) }
        }.sorted { ($0.at, $0.task) < ($1.at, $1.task) }
    }

    /// Those of `tasks` that are closed at a commit which could not be read, after another try.
    func unread(_ tasks: Set<String>, project: String) async -> Set<String> {
        let project = SwarmService.key(project)
        func open() -> Set<String> { tasks.filter { load(project)?[$0].map { $0.commit == nil } ?? false } }
        for task in open() { _ = await read(TaskKey(project: project, task: task), again: true)?.value }
        return open()
    }

    /// Waits until git has answered for every close noted so far.
    func settle() async {
        while let running = reading.values.first { _ = await running.read.value }
    }

    private func set(_ close: Close?, for task: String, in project: String) {
        closes[project]?[task] = close
        unsaved[project]?.updateValue(close, forKey: task)
    }

    /// Asks git for the closing commit, unless it is being asked. When git cannot answer, the record stays
    /// without one, and the next pass that needs it asks again: a later tip has the same code and more.
    @discardableResult
    private func read(_ key: TaskKey, again: Bool = false) -> Task<Bool?, Never>? {
        if again, let running = reading[key] { return running.read }
        guard let close = closes[key.project]?[key.task], close.commit == nil, let checkout = close.checkout else { return nil }
        reads += 1
        let number = reads
        let read = Task { () -> Bool? in
            let branch = FileManager.default.fileExists(atPath: checkout) ? await git.branch(of: checkout) : nil
            let tip = await closingTip(of: close.lane, checkout: checkout, project: key.project)
            // Reopened, or closed again, in the meantime.
            guard reading[key]?.number == number else { return nil }
            reading[key] = nil
            guard let tip, var close = closes[key.project]?[key.task] else { return nil }
            close.commit = tip
            close.branch = branch
            set(close, for: key.task, in: key.project)
            save(key.project)
            return true
        }
        reading[key] = (number, read)
        return read
    }

    /// A finished lane's folder is gone. Its branch may still be there, with work that main does not have,
    /// and it is removed only once main has everything.
    private func closingTip(of lane: String, checkout: String, project: String) async -> String? {
        if FileManager.default.fileExists(atPath: checkout) {
            // An agent that went to another branch closed the task there, and that branch's tip has the code. On no
            // branch nobody can say what becomes of it: read again once the worktree is on one.
            if lane != LockHolder.mainLane, await git.branch(of: checkout) == nil { return nil }
            return await git.tip("HEAD", in: checkout)
        }
        guard let branches = await branchGit.tips(in: project) else { return nil }
        if let tip = branches["refs/heads/" + lane] { return tip }
        return await git.tip("HEAD", in: project)
    }

    // MARK: The answer

    /// Open task → the closed prerequisite whose code is not in this checkout yet. For a checkout whose
    /// folder is gone, it answers for the main checkout, where the swarm would start again.
    ///
    /// Git is asked only about the prerequisites of tasks that could be claimed, and never about one closed
    /// in this same lane, a commit that has arrived, or a missing one while neither branch moves. What git
    /// has not answered within the limit is unsure, and the next pass gets that answer.
    ///
    /// A pass over the main checkout also forgets records, so that the file does not grow for ever. A task
    /// can be given a new prerequisite at any time, and one without a record holds nothing. So a record goes
    /// only when nothing open depends on it, main has its code, which every later lane then starts with, and
    /// it is older than `keepFor`, which gives the lanes of today time to take main in. One that never got
    /// its commit goes by its age alone.
    func hidden(project: String, checkout: String, graph: GraphSnapshot) async -> [String: HiddenCode] {
        let end = ProcessInfo.processInfo.systemUptime + limit
        let project = SwarmService.key(project), main = Self.real(project)
        if Self.real(checkout) != main { laneStarted(project: project) }
        let here = FileManager.default.fileExists(atPath: checkout) ? Self.real(checkout) : main
        guard let known = load(project) else { return [:] }
        let isPartial = unsaved[project] != nil
        guard isPartial || !known.isEmpty else { return [:] }
        func isFromHere(_ close: Close) -> Bool { close.lane == LockHolder.mainLane ? here == main : close.checkout == here }

        var needed = Set<String>()
        var waiting: [String: [String]] = [:]
        for edge in graph.edges where isPartial || known[edge.dependency] != nil {
            guard let task = graph.beads[edge.dependent], !IntakeDisplayStatus.isClosed(task.status) else { continue }
            needed.insert(edge.dependency)
            guard task.status == "open", !TaskGate.isGate(task),
                  let prerequisite = graph.beads[edge.dependency], prerequisite.status != "tombstone" else { continue }
            if let close = known[prerequisite.id] {
                // It is closed, even when the graph was read before that.
                if isFromHere(close) { continue }
            } else if !IntakeDisplayStatus.isClosed(prerequisite.status) {
                continue
            }
            waiting[task.id, default: []].append(prerequisite.id)
        }
        let prerequisites = Set(waiting.values.joined())
        let unread = prerequisites.filter { known[$0]?.commit == nil }.compactMap { read(TaskKey(project: project, task: $0), again: true) }
        for read in unread { _ = await answer(of: read, by: end) }

        let asked = (closes[project] ?? [:]).filter { prerequisites.contains($0.key) }
        let oldest = now().addingTimeInterval(-Self.keepFor)
        let spare = here == main ? known.filter { !needed.contains($0.key) && $0.value.at < oldest } : [:]
        let sources = asked.values.compactMap(\.source) + spare.values.filter { !isFromHere($0) }.compactMap(\.source)
        let answers = await present(Set(sources), in: here, project: project, by: end)
        forget(spare.filter { isFromHere($0.value) || $0.value.source.map { answers[$0] == true } ?? true }, project: project)

        return waiting.compactMapValues { prerequisites in
            prerequisites.compactMap { id -> HiddenCode? in
                // Reopened while git was asked: the graph holds the task then.
                if known[id] != nil, closes[project]?[id] == nil { return nil }
                // Not for one that was closed again: the answer is about the first close.
                let close = asked[id].flatMap { $0.at == closes[project]?[id]?.at ? $0.source : nil }
                let there = close.flatMap { answers[$0] }
                return there == true ? nil : HiddenCode(prerequisite: id, unsure: there == nil)
            }
            .min { ($0.unsure ? 1 : 0, $0.prerequisite) < ($1.unsure ? 1 : 0, $1.prerequisite) }
        }
    }

    /// Of the closed `tasks`, those whose code is not in `checkout` yet, and those git cannot say about: what a
    /// wake must wait for. br calls a task closed the moment an agent closes it, on whichever branch that was.
    /// A task with no recorded close holds nothing, as in `hidden`, which answers for the open tasks.
    func absent(_ tasks: Set<String>, project: String, checkout: String) async -> Set<String> {
        let end = ProcessInfo.processInfo.systemUptime + limit
        let project = SwarmService.key(project), main = Self.real(project)
        let here = FileManager.default.fileExists(atPath: checkout) ? Self.real(checkout) : main
        guard let known = load(project) else { return [] }
        func isFromHere(_ close: Close) -> Bool { close.lane == LockHolder.mainLane ? here == main : close.checkout == here }
        let waiting = tasks.filter { id in known[id].map { !isFromHere($0) } ?? false }
        guard !waiting.isEmpty else { return [] }
        let unread = waiting.filter { known[$0]?.commit == nil }.compactMap { read(TaskKey(project: project, task: $0), again: true) }
        for read in unread { _ = await answer(of: read, by: end) }
        let asked = (closes[project] ?? [:]).filter { waiting.contains($0.key) }
        let answers = await present(Set(asked.values.compactMap(\.source)), in: here, project: project, by: end)
        return waiting.filter { id in
            // Reopened while git was asked: it is open for br again, and the wake sees that itself.
            guard let close = asked[id] else { return false }
            return close.source.flatMap { answers[$0] } != true
        }
    }

    private func forget(_ spare: [String: Close], project: String) {
        // Not one that was closed again while git was asked.
        let old = spare.filter { closes[project]?[$0.key]?.at == $0.value.at }
        guard !old.isEmpty else { return }
        for task in old.keys { set(nil, for: task, in: project) }
        save(project)
    }

    /// Source → whether nothing waits for it in `checkout`. One that git did not answer for is left out.
    private func present(_ sources: Set<Source>, in checkout: String, project: String, by end: TimeInterval) async -> [Source: Bool] {
        var answers: [Source: Bool] = [:]
        var open: [Source] = []
        for source in sources {
            if arrived[checkout]?.contains(source.commit) == true { answers[source] = true } else { open.append(source) }
        }
        guard !open.isEmpty else { return answers }
        let (head, listing) = (tip(of: checkout), branches(of: project))
        // Both are awaited before either is used: the listing starts beside the head, and one that was left under way
        // when the head failed would end later, and be joined by the next look with the failure that it finished in.
        let (headAnswer, listingAnswer) = (await answer(of: head, by: end), await answer(of: listing, by: end))
        guard let tip = headAnswer, let branches = listingAnswer else { return answers }
        let place = Place(project: project, checkout: checkout, tip: tip, branches: branches)
        // In any order: a few that git can never answer for must not keep the others from their turn.
        open.shuffle()
        var isAnswering = true
        for start in stride(from: 0, to: open.count, by: Self.batch) {
            var asked: [(Source, Task<Bool?, Never>)] = []
            for source in open[start..<min(start + Self.batch, open.count)] {
                // Looked up now, since another pass may have asked in the meantime.
                if let known = known(source, at: place) {
                    answers[source] = known
                } else if isAnswering, ProcessInfo.processInfo.systemUptime < end {
                    asked.append((source, ask(source, at: place)))
                }
            }
            for (source, question) in asked { answers[source] = await answer(of: question, by: end) }
            if !asked.isEmpty, asked.allSatisfy({ answers[$0.0] == nil }) { isAnswering = false }
        }
        return answers
    }

    private func known(_ source: Source, at place: Place) -> Bool? {
        if arrived[place.checkout]?.contains(source.commit) == true { return true }
        guard let seen = missing[place.checkout], seen.tip == place.tip, let home = seen.homes[source],
              place.branches[home.branch] == home.tip else { return nil }
        return false
    }

    private func ask(_ source: Source, at place: Place) -> Task<Bool?, Never> {
        let question = Question(checkout: place.checkout, tip: place.tip, source: source, branchTip: source.branch.flatMap { place.branches[$0] })
        if let running = asking[question] { return running }
        let answer = Task { () -> Bool? in
            let there = await find(source, at: place)
            asking[question] = nil
            return there
        }
        asking[question] = answer
        return answer
    }

    /// A commit that is not in the checkout may never come: an amend, a rebase or a squash leaves the old
    /// one behind, and git still has it. So it must also be on a branch still. When the branch that closed
    /// the task has moved off it, that branch's tip has the code now. When that branch is gone and no other
    /// has the commit, there is nothing to wait for.
    private func find(_ source: Source, at place: Place) async -> Bool? {
        guard let there = await git.contains(source.commit, in: place.tip, checkout: place.checkout) else { return nil }
        if there { return arrive(source.commit, place) }
        guard let branch = source.branch, let tip = place.branches[branch] else {
            guard let others = await branchGit.tips(in: place.project, containing: source.commit) else { return nil }
            guard let home = others.min(by: { $0.key < $1.key }) else { return arrive(source.commit, place) }
            return await compare(source, Home(branch: home.key, tip: home.value), place)
        }
        if tip != source.commit {
            guard let isThere = await git.contains(source.commit, in: tip, checkout: place.project) else { return nil }
            if !isThere {
                move(source, to: tip, project: place.project)
                guard let there = await git.contains(tip, in: place.tip, checkout: place.checkout) else { return nil }
                if there { return arrive(tip, place) }
            }
            return await compare(isThere ? source : Source(commit: tip, branch: branch), Home(branch: branch, tip: tip), place)
        }
        return await compare(source, Home(branch: branch, tip: tip), place)
    }

    /// The commit is on a branch and not in the checkout. Its changes can be there under another id, when somebody
    /// rebased or cherry-picked the branch by hand and kept it.
    private func compare(_ source: Source, _ home: Home, _ place: Place) async -> Bool {
        switch await git.hasSameChanges(as: source.commit, in: place.tip, checkout: place.checkout) {
        case true?: return arrive(source.commit, place)
        case false?: return miss(source, home, place)
        // Not kept, so that the next pass asks again.
        case nil: return false
        }
    }

    private func arrive(_ commit: String, _ place: Place) -> Bool {
        arrived[place.checkout, default: []].insert(commit)
        return true
    }

    private func miss(_ source: Source, _ home: Home, _ place: Place) -> Bool {
        if missing[place.checkout]?.tip != place.tip { missing[place.checkout] = (place.tip, [:]) }
        missing[place.checkout]?.homes[source] = home
        return false
    }

    private func move(_ source: Source, to tip: String, project: String) {
        for (task, var close) in closes[project] ?? [:] where close.source == source {
            close.commit = tip
            set(close, for: task, in: project)
        }
        save(project)
    }

    private func tip(of checkout: String) -> Task<String?, Never> {
        if let running = tips[checkout] { return running }
        let answer = Task { () -> String? in
            let tip = await git.tip("HEAD", in: checkout)
            tips[checkout] = nil
            return tip
        }
        tips[checkout] = answer
        return answer
    }

    private func branches(of project: String) -> Task<[String: String]?, Never> {
        if let running = listings[project] { return running }
        let answer = Task { () -> [String: String]? in
            let branches = await branchGit.tips(in: project)
            listings[project] = nil
            return branches
        }
        listings[project] = answer
        return answer
    }

    private static func real(_ path: String) -> String { CheckoutPath.real(path) ?? path }

    // MARK: The file

    private func url(_ project: String) -> URL {
        let digest = SHA256.hash(data: Data(project.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(digest).json")
    }

    /// The project's closes, or nil when it has never had a branch lane. A file that does not decode, or
    /// that a newer build wrote, is moved aside: the next save would overwrite the only copy. One that
    /// cannot be read may be whole, so it stays and is read again at the next call.
    private func load(_ project: String) -> [String: Close]? {
        if let known = closes[project], unsaved[project] == nil { return known }
        let url = url(project)
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            guard (error as? CocoaError)?.code == .fileReadNoSuchFile else { return withoutFile(project, why: String(describing: error)) }
            guard unsaved.removeValue(forKey: project) != nil else { return nil }
            save(project)
            return closes[project]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var table: [String: Close] = [:], isNew = false
        if let version = try? decoder.decode(Version.self, from: data), version.v > Self.fileVersion {
            isNew = moveAside(url, as: "v\(version.v)", reason: "was written by a newer Flight Deck (v\(version.v))")
            guard isNew else { return withoutFile(project, why: "it could not be moved aside") }
        } else if let file = try? decoder.decode(File.self, from: data) {
            table = file.closes
        } else {
            isNew = moveAside(url, as: "corrupt", reason: "did not decode")
            guard isNew else { return withoutFile(project, why: "it could not be moved aside") }
        }
        let changes = unsaved.removeValue(forKey: project) ?? [:]
        for (task, close) in changes { table[task] = close }
        closes[project] = table
        // Also when it is empty: the file says that the project has lanes.
        if isNew || !changes.isEmpty { save(project) }
        return table
    }

    private func withoutFile(_ project: String, why: String) -> [String: Close]? {
        if unsaved[project] == nil {
            Self.logger.error("\(self.url(project).lastPathComponent, privacy: .public) is not used yet: \(why, privacy: .public)")
            unsaved[project] = [:]
            closes[project] = [:]
        }
        return closes[project]
    }

    private func save(_ project: String) {
        guard let closes = closes[project], unsaved[project] == nil else { return }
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

    private func moveAside(_ url: URL, as tag: String, reason: String) -> Bool {
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).\(tag)-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public); moved to \(aside.lastPathComponent, privacy: .public)")
            return true
        } catch {
            Self.logger.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public) and could not be moved aside: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}

/// What `LandingGit` does not answer: which branches there are, and which of them have a commit.
struct BranchGit: Sendable {
    private let runner: CommandRunner
    private let environment: @Sendable () async -> [String: String]

    init(runner: CommandRunner = SystemCommandRunner(),
         environment: @escaping @Sendable () async -> [String: String] = { await LandingGit.loginEnvironment() }) {
        self.runner = runner
        self.environment = environment
    }

    /// Full ref → its commit. Nil when git could not say, which is not "none".
    func tips(in project: String, containing commit: String? = nil) async -> [String: String]? {
        // Nothing inherited may re-aim git at another repository.
        var environment = await environment().filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        let arguments = ["for-each-ref", "--format=%(objectname) %(refname)"] + (commit.map { ["--contains", $0] } ?? []) + ["refs/heads"]
        let runner = runner, cwd = URL(fileURLWithPath: project, isDirectory: true)
        let run = Task.detached { [environment] in
            try? await runner.run(executable: "git", arguments: arguments, cwd: cwd, environment: environment, processGroup: true, onSpawn: nil)
        }
        guard let out = await answer(of: run, by: ProcessInfo.processInfo.systemUptime + LandingGit.patience) else {
            run.cancel()
            return nil
        }
        guard out.exitCode == 0 else { return nil }
        var tips: [String: String] = [:]
        for line in String(decoding: out.stdout, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { tips[String(parts[1])] = String(parts[0]) }
        }
        return tips
    }
}

/// The task's answer, or nil when it has none by `end`, in system uptime. The task itself goes on.
private func answer<T: Sendable>(of task: Task<T?, Never>, by end: TimeInterval) async -> T? {
    let (answers, answer) = AsyncStream.makeStream(of: T?.self)
    let timer = Task.detached {
        let left = max(0, end - ProcessInfo.processInfo.systemUptime)
        guard (try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))) != nil else { return }
        answer.yield(nil)
    }
    Task.detached {
        answer.yield(await task.value)
        timer.cancel()
    }
    for await first in answers { return first }
    return nil
}
