import Foundation
import IntakeKit

/// Work for agents that this program does not start itself: a folder of files. The factory writes a job, any
/// worker on this machine takes one (`fd-factory worker next`), and says when it is done.
///
/// A job is one file that moves: `open/` → `taken/` → `finished/` → `archive/`. A rename is atomic, so two
/// workers never get the same job and a program that is killed leaves a whole job behind. Nothing here needs
/// the factory to run: a worker can finish while it restarts.
struct Mailbox: Sendable {
    enum Kind: String, Codable, Sendable {
        /// A task of the graph, to build in a lane's worktree.
        case task
        /// A merge that git could not make, to settle in the landing folder.
        case integrate
        /// A planning turn: the answer is a file.
        case seat
    }

    struct Report: Codable, Equatable, Sendable {
        var ok: Bool
        var text: String?
        var seconds: Double?
        var tokens: Int?
        var dollars: Double?
    }

    struct Job: Codable, Equatable, Sendable {
        /// The file's name, so letters, digits, `-`, `_` and `.` only.
        var id: String
        var kind: Kind
        /// The task's id in br; the job's own id for the others. What `worker done` is given.
        var task: String
        var title: String
        var project: String
        /// Where the work happens.
        var worktree: String
        var branch: String?
        var prompt: String
        /// Where the answer of a planning turn goes.
        var answerFile: String?
        /// The project's test command, which the landing runs too.
        var gate: String?
        /// Which agent the plan asked for: "claude", "opus", its knobs.
        var agent: String?
        var model: String?
        var knobs: [String: String]?
        var createdAt: Date
        /// The agent that holds the task in br.
        var session: UUID?
        var agentName: String?
        /// Who did this task before it was sent back.
        var before: String?
        var worker: String?
        var takenAt: Date?
        var finishedAt: Date?
        var report: Report?
        /// What the factory told the worker since it took the job.
        var notes: [String]?
    }

    enum Folder: String { case open, taken, finished, archive }
    enum Failure: Error, LocalizedError {
        case notHeld(String)
        var errorDescription: String? { switch self { case .notHeld(let task): "no worker holds \(task): it is not in progress here" } }
    }

    let root: URL

    init(state: URL) throws {
        root = state.appendingPathComponent("mailbox", isDirectory: true)
        for folder in [Folder.open, .taken, .finished, .archive] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder.rawValue, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; return e
    }
    private static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    static func json<T: Encodable>(_ value: T) -> Data { (try? encoder().encode(value)) ?? Data() }

    private func url(_ folder: Folder, _ id: String) -> URL { root.appendingPathComponent(folder.rawValue).appendingPathComponent(id + ".json") }

    func jobs(_ folder: Folder) -> [Job] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder.rawValue).path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap { name in
            (try? Data(contentsOf: root.appendingPathComponent(folder.rawValue).appendingPathComponent(name))).flatMap { try? Self.decoder().decode(Job.self, from: $0) }
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    func post(_ job: Job) throws { try Self.json(job).write(to: url(.open, job.id), options: .atomic) }

    private func rewrite(_ job: Job, in folder: Folder) throws { try Self.json(job).write(to: url(folder, job.id), options: .atomic) }

    /// Moves a job and changes it. Nil when somebody else moved it first. The new content is written after the
    /// move: only the one that moved it may write it.
    private func move(_ job: Job, _ from: Folder, _ to: Folder) throws -> Job? {
        guard rename(url(from, job.id).path, url(to, job.id).path) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try rewrite(job, in: to)
        return job
    }

    // MARK: The worker's side

    /// How long a task that was sent back waits for the worker that did it, which knows the code.
    static let keptFor: TimeInterval = 60

    private func isKept(_ job: Job, now: Date) -> Bool {
        // One that has other work would not come in time.
        guard let before = job.before, now.timeIntervalSince(job.createdAt) < Self.keptFor else { return false }
        return held(by: before).isEmpty
    }

    /// Who finished `task` last.
    func lastWorker(on task: String) -> String? {
        (jobs(.finished) + jobs(.archive)).filter { $0.task == task && $0.finishedAt != nil }.max { $0.finishedAt! < $1.finishedAt! }?.worker
    }

    /// What `worker` holds already, for one that lost its answer, else its own task that was sent back, else the
    /// oldest open job. Nil: there is none.
    func take(as worker: String, kinds: Set<Kind>? = nil, now: Date = Date()) throws -> Job? {
        if let mine = held(by: worker).first(where: { kinds?.contains($0.kind) ?? true }) { return mine }
        let open = jobs(.open).filter { kinds?.contains($0.kind) ?? true }
        for var job in open.filter({ $0.before == worker }) + open.filter({ $0.before != worker && !isKept($0, now: now) }) {
            job.worker = worker
            job.takenAt = Date()
            if let taken = try move(job, .open, .taken) { return taken }
        }
        return nil
    }

    func held(by worker: String) -> [Job] { jobs(.taken).filter { $0.worker == worker } }

    /// By the task's id or the job's own.
    func taken(_ name: String) throws -> Job {
        guard let job = jobs(.taken).first(where: { $0.task == name || $0.id == name }) else { throw Failure.notHeld(name) }
        return job
    }

    /// Says that the work goes on. Answers what the factory has to tell.
    func heartbeat(_ name: String) throws -> Job {
        let job = try taken(name)
        guard utimensat(AT_FDCWD, url(.taken, job.id).path, nil, 0) == 0 else { throw Failure.notHeld(name) }
        return job
    }

    func finish(_ name: String, _ report: Report) throws -> Job {
        var job = try taken(name)
        job.finishedAt = Date()
        var report = report
        if report.seconds == nil, let since = job.takenAt { report.seconds = Date().timeIntervalSince(since).rounded() }
        job.report = report
        guard let done = try move(job, .taken, .finished) else { throw Failure.notHeld(name) }
        return done
    }

    // MARK: The factory's side

    func archive(_ job: Job) { _ = try? move(job, .finished, .archive) }

    /// Takes back a job that is no longer wanted.
    func withdraw(where isIt: (Job) -> Bool) {
        for folder in [Folder.open, .taken] { for job in jobs(folder) where isIt(job) { try? FileManager.default.removeItem(at: url(folder, job.id)) } }
    }

    /// When a taken job was last heard of.
    func lastSign(_ job: Job) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url(.taken, job.id).path))?[.modificationDate] as? Date
    }

    /// Gives a job whose worker went silent to the next one. Its worktree stays as it is.
    func putBack(_ job: Job) {
        var job = job
        job.notes = (job.notes ?? []) + ["\(job.worker ?? "A worker") took this and went silent. Its work so far is in the worktree."]
        job.worker = nil
        job.takenAt = nil
        _ = try? move(job, .taken, .open)
    }

    /// Whether the job is still there to read it.
    func note(_ text: String, session: UUID) -> Bool {
        for folder in [Folder.taken, .open] {
            guard var job = jobs(folder).first(where: { $0.session == session }) else { continue }
            job.notes = (job.notes ?? []) + [text]
            // A worker may finish between the read and this write, and must not come back from the dead.
            guard FileManager.default.fileExists(atPath: url(folder, job.id).path) else { continue }
            return (try? rewrite(job, in: folder)) != nil
        }
        return false
    }
}
