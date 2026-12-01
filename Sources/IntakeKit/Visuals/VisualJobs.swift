import Foundation

// Visual jobs (planning v2 §9 "Making a visual", §11 "Visual requests from rounds"). A job is one
// visual to make: from a thread's `makeVisual` or `addAlternate`, or from a round's
// `visualRequest` or proposed alternate. ThreadRunner is the only writer of `visuals/`, and so of
// every file here; the app and the phone read them to draw a block's state ("Generating…",
// "couldn't make this visual") and only ever append commands.
//
// ```
// visuals/<id>/jobs.json      [VisualJob], oldest first, rewritten whole
// visuals/<id>/draft-<n>/     the draft a job's agent writes into; renamed to r<n> when final
// visuals/.state/rounds.cursor   the last checkpoint whose visual requests became jobs
// ```
//
// Visuals need no approval (ruling 2026-12-01): every job is queued. A visual stays unmade only
// when its job fails, after the runner has put it back up to `maxRequeues` more times.
// `visuals/.state/approved.json`, which older intakes hold, is no longer read.

/// One visual to make.
public struct VisualJob: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Never written now. Older intakes hold jobs a round offered as a chip; the runner queues
        /// them at its start (`ThreadKeeper.settleStrandedJobs`). Kept so those files still decode.
        case suggested
        case queued, running, done, failed
    }

    /// Stable from where it came from, so a job a crashed runner left is the same job again:
    /// `t-<thread>-<turn>-<action>` or `cp<checkpoint>-<index>`.
    public var id: String
    public var visualID: VisualID
    public var kind: String
    public var brief: String
    /// Why an alternate was proposed; nil for a visual's first representation.
    public var reason: String?
    /// The block's caption line when this job put the block in the plan.
    public var caption: String?
    /// An alternate goes into the filmstrip, never in place of the primary (D16).
    public var alternate: Bool
    public var by: VisualMaker
    /// The thread whose session makes it; nil for a round's request, which runs on the intake's
    /// integrator in a fresh session.
    public var thread: ThreadID?
    /// The plan checkpoint it was asked for on.
    public var checkpoint: Int
    public var state: State
    /// Agent runs so far (the first and its retries, at most `1 + ThreadRunner.retries`).
    public var attempts: Int
    /// Why it failed, as the block shows it ("couldn't make this visual: …").
    public var failure: String?
    /// The revision it made, once `done`.
    public var revision: Int?
    /// The estimate a suggested chip shows, from the provider's manifest.
    public var cost: StructuredQuestion.Cost?
    /// The session a round job's retries resume. A thread job resumes its thread's.
    public var sessionID: String?
    /// Who makes a round's job: the integrator of the round that asked (A2-9). nil for a thread
    /// job (its thread's agent) and on jobs written before it (the intake's integrator).
    public var maker: ModelChoice?
    public var createdAt: Date
    public var endedAt: Date?
    /// A comp's base: the revision its agent wrote the delta against, fixed when the job first took
    /// a number, so taking another number later (a canvas checkpoint someone else holds) keeps it.
    /// nil on jobs written before, which use the revision before their own.
    public var base: Int? = nil
    /// The draft number a move to `revision` started from (a canvas checkpoint someone else holds):
    /// written before the draft moves, so a runner that stops between the two adopts the draft.
    public var movedFrom: Int? = nil
    /// The canvas checkpoint every attempt of a comp goes back to before it streams (NEW-5, NEW-6):
    /// `<visual>-r<base>`, or with no comp to build on, the job's anchor `<visual>-job-<job>-base`,
    /// retained at the canvas head before attempt 1. Recorded before attempt 1 runs; a rerun reuses it.
    public var baseCheckpoint: String? = nil
    /// How many times the runner has put this job back up after it failed; nil before the first.
    /// Persisted, so a restart does not give a job more runs than `maxRequeues` allows.
    public var requeues: Int? = nil

    /// A failed job is put back up this many times: three runs in all, each with the runner's
    /// own agent retries.
    public static let maxRequeues = 2

    public init(id: String, visualID: VisualID, kind: String, brief: String, reason: String? = nil, caption: String? = nil,
                alternate: Bool = false, by: VisualMaker, thread: ThreadID? = nil, checkpoint: Int, state: State = .queued,
                attempts: Int = 0, failure: String? = nil, revision: Int? = nil, cost: StructuredQuestion.Cost? = nil,
                sessionID: String? = nil, maker: ModelChoice? = nil, createdAt: Date, endedAt: Date? = nil) {
        self.id = id; self.visualID = visualID; self.kind = kind; self.brief = brief; self.reason = reason
        self.caption = caption; self.alternate = alternate; self.by = by; self.thread = thread
        self.checkpoint = checkpoint; self.state = state; self.attempts = attempts; self.failure = failure
        self.revision = revision; self.cost = cost; self.sessionID = sessionID; self.maker = maker
        self.createdAt = threadMillisecondRounded(createdAt); self.endedAt = endedAt.map(threadMillisecondRounded)
    }

    /// Waiting for the runner: queued, or running when a runner died under it.
    public var isWaiting: Bool { state == .queued || state == .running }
}

/// `visuals/` as jobs see it. Reads for everyone; writes for ThreadRunner alone.
public struct VisualJobStore: Sendable {
    public let intakeDirectory: URL
    public init(intakeDirectory: URL) { self.intakeDirectory = intakeDirectory }

    private var tape: TapeStore { TapeStore(intakeDirectory: intakeDirectory) }
    public var root: URL { tape.visualsRoot }
    /// `visuals/.state/`: bookkeeping in a folder no visual id can name (ids never start with
    /// `.`), so a visual called `rounds.cursor` can't take the cursor's place (A1-7).
    public var stateDirectory: URL { root.appendingPathComponent(".state", isDirectory: true) }
    public var roundsCursorURL: URL { stateDirectory.appendingPathComponent("rounds.cursor") }
    public func jobsURL(_ id: VisualID) -> URL { tape.visualsDirectory(id).appendingPathComponent("jobs.json") }
    public func draftDirectory(_ id: VisualID, r: Int) -> URL {
        tape.visualsDirectory(id).appendingPathComponent("draft-\(r)", isDirectory: true)
    }

    // MARK: Reading

    public func jobs(_ id: VisualID) -> [VisualJob] {
        (try? Data(contentsOf: jobsURL(id))).flatMap { try? ThreadStore.decoder.decode([VisualJob].self, from: $0) } ?? []
    }

    /// Every visual folder with a jobs file, by id.
    public func allJobs() -> [VisualJob] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().compactMap(VisualID.init(rawValue:)).flatMap(jobs)
    }

    /// The job a block shows: the newest one not yet done, else nil. A done job's revision is the
    /// block itself.
    public func current(_ id: VisualID) -> VisualJob? {
        jobs(id).last { $0.state != .done }
    }

    /// What release says of a visual with nothing stored, by its newest job: "`x` failed: <reason>",
    /// "`x` is still being made", or "`x` was never made" when no job ever asked for it.
    public func unmadeSummary(_ id: String) -> String {
        guard let visual = VisualID(rawValue: id), let job = current(visual) else { return "`\(id)` was never made" }
        switch job.state {
        case .failed: return "`\(id)` failed: \(job.failure ?? "no reason was recorded")"
        case .queued, .running, .suggested: return "`\(id)` is still being made"
        case .done: return "`\(id)` was never made"
        }
    }

    public func roundsCursor() -> Int {
        (try? String(contentsOf: roundsCursorURL, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    /// A job to run, or a checkpoint's requests not yet read: ThreadRunner's work beside threads.
    /// `toStart` is the app asking whether to start a runner: a runner's own start queues a
    /// suggested job and puts a failed one back (`ThreadKeeper.settleStrandedJobs`),
    /// so those count then. A runner already alive does not count them, or it would never exit.
    public func hasPendingWork(toStart: Bool = false) -> Bool {
        let jobs = allJobs()
        if jobs.contains(where: \.isWaiting) { return true }
        if toStart, jobs.contains(where: { $0.state == .suggested }) || !requeueable(jobs).isEmpty { return true }
        return RoundVisualRecord.checkpoints(in: tape).contains { $0 > roundsCursor() }
    }

    /// The failed jobs the runner may put back up: runs left to give, and no later job on the same
    /// visual (a round that asked again made its own).
    public func requeueable(_ jobs: [VisualJob]) -> [VisualJob] {
        jobs.filter { job in
            guard job.state == .failed, (job.requeues ?? 0) < VisualJob.maxRequeues else { return false }
            return jobs.last { $0.visualID == job.visualID }?.id == job.id
        }
    }

    /// Changes when any job file or a checkpoint's record of requests could have.
    /// A `stat` per file: each checkpoint's `visual-requests.json` too, since a file written into
    /// an existing checkpoint folder does not move `checkpoints/`'s own stamp.
    public func fingerprint() -> Int {
        var h = Hasher()
        h.combine(FileStamp(root))
        h.combine(FileStamp(roundsCursorURL))
        let checkpoints = tape.intakeDirectory.appendingPathComponent("checkpoints", isDirectory: true)
        h.combine(FileStamp(checkpoints))
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: checkpoints.path)) ?? []).sorted() {
            h.combine(FileStamp(checkpoints.appendingPathComponent(name).appendingPathComponent(RoundVisualRecord.fileName)))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        // Each visual's folder too: `block.json`, `jobs.json` and a new `r<n>` are all replaced or
        // renamed into it, which moves its stamp (A2-3); a revision's own folder for its snapshots.
        for id in names.sorted().compactMap(VisualID.init(rawValue:)) {
            let folder = tape.visualsDirectory(id)
            h.combine(FileStamp(folder))
            h.combine(FileStamp(jobsURL(id)))
            for entry in ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where entry.hasPrefix("r") {
                h.combine(FileStamp(folder.appendingPathComponent(entry)))
            }
        }
        return h.finalize()
    }

    // MARK: Writing (ThreadRunner only)

    func save(_ jobs: [VisualJob], for id: VisualID) throws {
        try IntakeDirectory.create(tape.visualsDirectory(id), in: intakeDirectory)
        try IntakeJSON.encoder.encode(jobs).write(to: jobsURL(id), options: .atomic)
    }

    /// Adds or replaces `job` by id.
    func upsert(_ job: VisualJob) throws {
        var all = jobs(job.visualID)
        if let i = all.firstIndex(where: { $0.id == job.id }) { all[i] = job } else { all.append(job) }
        try save(all, for: job.visualID)
    }

    func saveRoundsCursor(_ checkpoint: Int) throws {
        try IntakeDirectory.create(stateDirectory, in: intakeDirectory)
        try Data("\(checkpoint)\n".utf8).write(to: roundsCursorURL, options: .atomic)
    }
}

/// Names a visual a thread asks for without naming it: the kind's last word and six hex digits of
/// a hash of where it was asked, so a turn rerun after a crash names the same visual.
public enum VisualIDs {
    public static func make(kind: String, thread: ThreadID, turn: Int, action: Int) -> VisualID {
        let word = kind.split(separator: ".").last.map(String.init)?.lowercased()
            .filter { ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" } ?? ""
        let hex = ThreadIDs.stable("visual\u{0}\(thread.raw.uuidString)\u{0}\(turn)\u{0}\(action)").uuidString
            .replacingOccurrences(of: "-", with: "").lowercased().prefix(6)
        let head = word.isEmpty || !(word.first!.isLetter || word.first!.isNumber) ? "visual" : String(word.prefix(40))
        return VisualID(rawValue: "\(head)-\(hex)") ?? VisualID(rawValue: "visual-\(hex)")!
    }

    public static func job(thread: ThreadID, turn: Int, action: Int) -> String {
        "t-\(thread.raw.uuidString.lowercased())-\(turn)-\(action)"
    }

    public static func job(checkpoint: Int, index: Int) -> String { "cp\(checkpoint)-\(index)" }
}
