import Foundation

/// The on-disk shape of one intake's shaping run, shared by the app process and the detached
/// runner: `tape.json` (the authoritative state), `commands.jsonl` (an append-only queue the
/// app writes and the runner drains), `checkpoints/<id>/` (the files each round produced),
/// `work/` (a round's scratch) and `runs/<run>/`, one per harness child — `run.json` (pid and
/// exit, see `RunRecord`), `schema.json`, `stdout` (the harness's JSONL, appended live by its
/// single writer as the child runs), `stderr` (written at exit), `activity.json` (the live
/// `SeatActivity`, replaced atomically by `ActivityPublisher` — see `activities(forRound:)`) and
/// `result.json` (the seat's `SeatResult`, once its output parses — see `seatResult(run:)`).
/// Not a single index file — the directory is the unit, same rationale as `IntakeStore`.
/// The rule for every runner and store write under an intake (A-I1): it may make a folder
/// inside the intake's directory, never the intake's directory itself. Trash and Discard move or
/// delete that directory while a runner may still be writing; recreating it would spend the
/// runner's next write on a ghost intake at the old path, and Finder's Put Back would then fail
/// because the name is taken. Only `IntakeStore` creates an intake's directory.
public enum IntakeDirectory {
    public struct Gone: Error, Equatable {
        public let path: String
    }

    /// Throws `Gone` unless `intake` exists.
    public static func require(_ intake: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: intake.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw Gone(path: intake.path) }
    }

    /// Creates `directory`, a folder inside `intake`, while `intake` exists.
    public static func create(_ directory: URL, in intake: URL) throws {
        try require(intake)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}

public struct TapeStore: Sendable {
    public let intakeDirectory: URL
    public init(intakeDirectory: URL) {
        self.intakeDirectory = intakeDirectory
    }

    public var tapeURL: URL { intakeDirectory.appendingPathComponent("tape.json") }
    public var commandsURL: URL { intakeDirectory.appendingPathComponent("commands.jsonl") }

    public func checkpointDirectory(_ id: Int) -> URL {
        intakeDirectory.appendingPathComponent("checkpoints", isDirectory: true).appendingPathComponent(String(id), isDirectory: true)
    }
    public func workDirectory() -> URL {
        intakeDirectory.appendingPathComponent("work", isDirectory: true)
    }
    public func runDirectory(_ name: String) -> URL {
        intakeDirectory.appendingPathComponent("runs", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }
    /// `revisions/<k>/`: where the app leaves a send-back's amended `changeset.json` and its
    /// `graph.json` before sending `.revise`, for the `.yourReview` round to copy into the review
    /// checkpoint. The app writes it; the runner only reads it.
    public func revisionDirectory(_ number: Int) -> URL {
        intakeDirectory.appendingPathComponent("revisions", isDirectory: true)
            .appendingPathComponent(String(number), isDirectory: true)
    }

    /// Every seat's `runs/<run>/activity.json` for one planned round, keyed by run directory
    /// name (`refine-1-reviewer`, `draft-0-drafter-1-fallback`, …). A pure read, safe from any
    /// process: `ActivityPublisher` only ever replaces the file atomically. A run with no
    /// activity yet, or one that fails to decode, is simply absent.
    public func activities(forRound planned: PlannedRound) -> [String: SeatActivity] {
        var out: [String: SeatActivity] = [:]
        for name in runNames(forRound: planned) {
            let file = runDirectory(name).appendingPathComponent("activity.json")
            guard let data = try? Data(contentsOf: file),
                  let activity = try? IntakeJSON.decoder.decode(SeatActivity.self, from: data) else { continue }
            out[name] = activity
        }
        return out
    }

    /// A seat's `runs/<run>/result.json` (see `SeatResult`) — nil until that seat's output has
    /// parsed, and for a run that failed or a file that doesn't decode.
    public func seatResult(run: String) -> SeatResult? {
        guard let data = try? Data(contentsOf: runDirectory(run).appendingPathComponent("result.json")) else { return nil }
        return try? IntakeJSON.decoder.decode(SeatResult.self, from: data)
    }

    /// Replaced atomically, like `activity.json`: the app's poller may read it at any moment.
    func writeSeatResult(_ result: SeatResult, run: String) throws {
        let dir = runDirectory(run)
        try IntakeDirectory.create(dir, in: intakeDirectory)
        try IntakeJSON.encoder.encode(result).write(to: dir.appendingPathComponent("result.json"), options: .atomic)
    }

    /// The `runs/` directory names one planned round's seats have created so far. Listed rather
    /// than derived from the config, because a fallback or a retry adds a run the config never
    /// named — and the app's poller stats each one's files itself (`IntakeService`), so an idle
    /// tick costs a stat per seat rather than the decode `activities(forRound:)` does.
    public func runNames(forRound planned: PlannedRound) -> [String] {
        let runs = intakeDirectory.appendingPathComponent("runs", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []
        return names.filter { $0.hasPrefix(planned.runNamePrefix) }.sorted()
    }

    /// The seats of `planned` that failed on their own, read off each run's finished
    /// `activity.json`: what `Tape.stopFailures` keeps of a round ⏹ threw away. A run started
    /// before `since` (an earlier attempt's, left on disk) is not this round's; a run whose error
    /// is "stopped" is the stop's own casualty, not a failure. A failed run whose `-fallback`
    /// sibling ran and did not fail names that agent as `replacedBy`.
    public func seatFailures(forRound planned: PlannedRound, since: Date?) -> [SeatFailure] {
        let floor = since?.addingTimeInterval(-1)
        var activities: [String: SeatActivity] = [:]
        for run in runNames(forRound: planned) {
            guard let data = try? Data(contentsOf: runDirectory(run).appendingPathComponent("activity.json")),
                  let a = try? IntakeJSON.decoder.decode(SeatActivity.self, from: data),
                  floor.map({ a.startedAt >= $0 }) ?? true else { continue }
            activities[run] = a
        }
        func failed(_ a: SeatActivity) -> String? {
            guard a.finished, let error = a.error, !error.isEmpty, error != "stopped" else { return nil }
            return error
        }
        return activities.keys.sorted().compactMap { run in
            guard let a = activities[run], let detail = failed(a) else { return nil }
            let replacedBy = activities[run + "-fallback"].flatMap { failed($0) == nil ? $0.agent : nil }
            return SeatFailure(run: run, agent: a.agent, detail: detail, replacedBy: replacedBy)
        }
    }

    /// `.empty` when the file is absent or fails to decode — a corrupt tape is never a crash,
    /// it's a fresh start (the checkpoints directory still has whatever real work happened;
    /// only the index is gone).
    public func loadTape() -> Tape {
        guard let data = try? Data(contentsOf: tapeURL),
              let tape = try? IntakeJSON.decoder.decode(Tape.self, from: data) else {
            return .empty
        }
        return tape
    }

    public func saveTape(_ t: Tape) throws {
        try IntakeDirectory.require(intakeDirectory)
        try IntakeJSON.encoder.encode(t).write(to: tapeURL, options: .atomic)
    }

    /// One `CommandEnvelope` per line, appended with a single `FileHandle` write rather than
    /// a rewrite of the whole file — the runner may be reading `commandsURL` concurrently, and
    /// `commands(after:)`'s torn-line tolerance exists specifically to cover a reader catching
    /// this write mid-flight.
    public func appendCommand(_ c: TapeCommand) throws -> Int {
        try IntakeDirectory.require(intakeDirectory)
        // The seq is the highest on file plus one, so reading it and writing the line must be one
        // step across processes: the app, the phone path and the runner all append here.
        return try LockedAppend.withLock(on: LockedAppend.lockURL(for: commandsURL)) { try appendUnlocked(c) }
    }

    /// Reads, composes and appends in ONE critical section, under the same lock as
    /// `appendCommand`: `compose` gets every command on file and returns the one to append, or
    /// nil to append nothing. For a command built from what is already queued — an
    /// auto-accepted thread diff carries the whole plan, so it must be composed on the newest
    /// queued edit, and no edit may land between that read and this append, or it is lost.
    /// `compose` runs holding the lock: it must not append itself, or it waits on itself.
    @discardableResult
    public func appendCommand(composing compose: (_ current: [CommandEnvelope]) throws -> TapeCommand?) throws -> Int? {
        try IntakeDirectory.require(intakeDirectory)
        return try LockedAppend.withLock(on: LockedAppend.lockURL(for: commandsURL)) {
            guard let command = try compose(readCommandLines()) else { return nil }
            return try appendUnlocked(command)
        }
    }

    /// The append itself; the caller holds the commands lock.
    private func appendUnlocked(_ c: TapeCommand) throws -> Int {
        do {
            let seq = (commandLines().compactMap { try? Self.lineDecoder.decode(SeqOnly.self, from: $0).seq }.max() ?? 0) + 1
            var line = try Self.lineEncoder.encode(CommandEnvelope(seq: seq, command: c))
            line.append(0x0A) // "\n" — one line per command, never a multi-line pretty-print.

            if !FileManager.default.fileExists(atPath: commandsURL.path) {
                FileManager.default.createFile(atPath: commandsURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: commandsURL)
            defer { try? handle.close() }
            // A prior append that crashed mid-write leaves a torn final line with no trailing
            // newline. Appending straight onto that would glue this command onto the garbage,
            // corrupting both — and since a torn line is silently dropped by `commands(after:)`,
            // the command riding in on it (a pause/stop the user just asked for) would vanish
            // with no error anywhere. Closing that line out with its own newline first keeps this
            // append self-contained regardless of what the file already ends with.
            if let existing = try? Data(contentsOf: commandsURL), let last = existing.last, last != 0x0A {
                handle.seekToEndOfFile()
                handle.write(Data([0x0A]))
            }
            handle.seekToEndOfFile()
            handle.write(line)
            return seq
        }
    }

    /// Commands with `seq > seq`, in file order. Skips a torn last line (no trailing newline,
    /// or invalid JSON) rather than treating it as fatal — that's the read side of
    /// `appendCommand` not being an atomic rewrite.
    public func commands(after seq: Int) -> [CommandEnvelope] {
        readCommandLines().filter { $0.seq > seq }
    }

    /// A line whose command kind this build doesn't know (one a newer build queued) is dropped
    /// here like a torn line — never fatal to the read.
    private func readCommandLines() -> [CommandEnvelope] {
        commandLines().compactMap { try? Self.lineDecoder.decode(CommandEnvelope.self, from: $0) }
    }

    private func commandLines() -> [Data] {
        guard let data = try? Data(contentsOf: commandsURL) else { return [] }
        return LockedAppend.lines(of: data)
    }

    /// Just a line's `seq`, so a command `readCommandLines` can't decode still counts toward the
    /// next one: reused, the new command would sit at or below a seq the runner already acked
    /// past, and never be read.
    private struct SeqOnly: Decodable { let seq: Int }

    /// Writes the round's files into `checkpoints/<id>/` first, and only then appends the
    /// checkpoint and saves the tape. A crash between those two steps leaves an orphan
    /// directory `loadTape` never sees (it only reads `tape.json`) — and because the
    /// checkpoint id a rerun assigns is `(tape.head?.id ?? 0) + 1`, that rerun reuses exactly
    /// this id, so any stale file from the dead attempt is removed first rather than left to
    /// mix with the new one.
    public func writeCheckpoint(_ cp: Checkpoint, files: [String: Data], into tape: inout Tape) throws {
        try writeCheckpoint(cp, files: files, into: &tape, beforeSave: {})
    }

    /// `beforeSave` runs between the files landing and the tape save — a test seam for failing
    /// exactly that save (`IntakeRunner.Hooks.beforeCheckpointSave`).
    func writeCheckpoint(_ cp: Checkpoint, files: [String: Data], into tape: inout Tape,
                         beforeSave: () throws -> Void) throws {
        let dir = checkpointDirectory(cp.id)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
        try IntakeDirectory.create(dir, in: intakeDirectory)
        for (name, data) in files {
            // Names are relative paths (a draft round writes `drafts/<i>.md`), so each file's
            // own parent may not exist yet.
            let url = dir.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Atomic, like every other tape write: a crash mid-write must not leave a torn
            // plan.md or changeset.json in a directory the next load might trust.
            try data.write(to: url, options: .atomic)
        }

        try beforeSave()
        var next = tape
        next.checkpoints.append(cp)
        try saveTape(next)
        tape = next
    }

    // MARK: - Plan layers

    /// The human's edited copy of a checkpoint's plan — see `PlanLayers`.
    public func userEditsURL(checkpoint: Int) -> URL {
        checkpointDirectory(checkpoint).appendingPathComponent(PlanLayers.userName)
    }

    /// The human's edited markdown for `checkpoint`, or nil when they haven't edited it —
    /// unwrapped, like every plan read (`PlanLayers.readPlan`), so a layer saved wrapped before
    /// plans were stored unwrapped still diffs cleanly against its generated plan.
    public func userEdits(checkpoint: Int) -> String? {
        (try? Data(contentsOf: userEditsURL(checkpoint: checkpoint))).map(PlanLayers.readPlan)
    }

    /// What the human sees, and what the next round reads when this checkpoint is the head.
    public func effectivePlan(checkpoint: Int) -> String? {
        PlanLayers.effectivePlan(checkpointDirectory(checkpoint))
    }

    /// The newest checkpoint on `tape` that has a plan (every one does today: a draft
    /// checkpoint through its drafts, every later one through `plan.md`). Its EFFECTIVE plan is
    /// the one the next round reads; an edit to any older checkpoint is kept, and shown, but
    /// feeds nothing.
    public func headPlanCheckpoint(in tape: Tape) -> Int? {
        tape.checkpoints.last { PlanLayers.generatedURL(checkpointDirectory($0.id)) != nil }?.id
    }

    /// Runner-only (the runner applies `.editPlan`; the app never writes a checkpoint): stores
    /// `markdown` as `checkpoint`'s `plan.user.md`, atomically. Markdown identical to the
    /// generated plan removes the layer instead — a human who reverted every hunk has no
    /// edits, and an empty diff must not reach the next prompt as "the human edited this".
    /// `plan.md` itself is never touched.
    ///
    /// Stored unwrapped (`MarkdownUnwrap`), and compared with the generated plan unwrapped: on a
    /// checkpoint recorded wrapped, an editor that loaded it unwrapped sends back a reflow of
    /// the generated plan, and that alone must read as no edit, not as every paragraph edited.
    public func writeUserEdits(checkpoint: Int, markdown: String) throws {
        let url = userEditsURL(checkpoint: checkpoint)
        let markdown = MarkdownUnwrap.unwrap(markdown)
        if markdown == PlanLayers.generatedPlan(checkpointDirectory(checkpoint)) {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            // No layer, nothing for a thread to have contributed to.
            try? FileManager.default.removeItem(at: threadEditSourcesURL(checkpoint: checkpoint))
            return
        }
        try Data(markdown.utf8).write(to: url, options: .atomic)
    }

    /// `checkpoints/<id>/plan.user.threads.json`: which ask threads' accepted diffs are in the
    /// checkpoint's `plan.user.md` (spec §5, "records the thread as its source"). The layer itself
    /// is the whole edited plan, the same bytes a hand edit writes, so without this a round
    /// could not tell a thread's change from the human's own.
    public func threadEditSourcesURL(checkpoint: Int) -> URL {
        checkpointDirectory(checkpoint).appendingPathComponent("plan.user.threads.json")
    }

    /// The threads whose accepted diffs are in `checkpoint`'s edit layer, oldest first; empty
    /// with none (or no layer).
    public func threadEditSources(checkpoint: Int) -> [ThreadEditSource] {
        guard userEdits(checkpoint: checkpoint) != nil,
              let data = try? Data(contentsOf: threadEditSourcesURL(checkpoint: checkpoint)) else { return [] }
        return (try? IntakeJSON.decoder.decode([ThreadEditSource].self, from: data)) ?? []
    }

    /// Runner-only, beside `writeUserEdits`: records that `source`'s diff is in the layer. Once
    /// per diff, so a refolded command adds nothing.
    public func recordThreadEdit(checkpoint: Int, _ source: ThreadEditSource) throws {
        let url = threadEditSourcesURL(checkpoint: checkpoint)
        var sources = (try? Data(contentsOf: url)).flatMap { try? IntakeJSON.decoder.decode([ThreadEditSource].self, from: $0) } ?? []
        guard !sources.contains(source) else { return }
        sources.append(source)
        try IntakeJSON.encoder.encode(sources).write(to: url, options: .atomic)
    }

    /// Runner-only (N1): `source`'s accept was taken back by the human's typing; it no longer
    /// names a change in `checkpoint`'s layer.
    public func withdrawThreadEdit(checkpoint: Int, _ source: ThreadEditSource) throws {
        let url = threadEditSourcesURL(checkpoint: checkpoint)
        guard let data = try? Data(contentsOf: url),
              var sources = try? IntakeJSON.decoder.decode([ThreadEditSource].self, from: data), sources.contains(source) else { return }
        sources.removeAll { $0 == source }
        try IntakeJSON.encoder.encode(sources).write(to: url, options: .atomic)
    }

    /// Runner-only, after a hand edit lands on `checkpoint` (A-6): drops each thread source whose
    /// change the edit reverted — its passage reads as the old text again and the new text is
    /// gone — so the next round is not told "Its change is already in the plan" about a change
    /// the human took back. A source whose diff can't be read is kept.
    public func pruneThreadEdits(checkpoint: Int, markdown: String, diff: (ThreadEditSource) -> ThreadDiff?) throws {
        let url = threadEditSourcesURL(checkpoint: checkpoint)
        guard let data = try? Data(contentsOf: url),
              let sources = try? IntakeJSON.decoder.decode([ThreadEditSource].self, from: data) else { return }
        let kept = sources.filter { source in
            guard let d = diff(source), !d.old.isEmpty else { return true }
            return !(markdown.contains(d.old) && (d.new.isEmpty || !markdown.contains(d.new)))
        }
        guard kept != sources else { return }
        try IntakeJSON.encoder.encode(kept).write(to: url, options: .atomic)
    }

    /// Every note on `tape` for the app to list or highlight: the ones rounds already consumed,
    /// oldest first, each with the checkpoint that consumed it, then the ones still pending
    /// (`consumedBy` nil). A note that is somehow both is listed once, as consumed.
    public func notes(in tape: Tape) -> [TapeNote] {
        var seen = Set<UUID>()
        var out: [TapeNote] = []
        for cp in tape.checkpoints {
            for note in cp.record.annotations where seen.insert(note.id).inserted {
                out.append(TapeNote(note: note, consumedBy: cp.id))
            }
        }
        for note in tape.pendingNotes where seen.insert(note.id).inserted {
            out.append(TapeNote(note: note, consumedBy: nil))
        }
        return out
    }

    // `commands.jsonl` has no dates to worry about, but it still must never be pretty-printed
    // — `IntakeJSON.encoder`'s `.prettyPrinted` would spread one command across several lines
    // and break the one-line-per-command contract `appendCommand`/`commands(after:)` share.
    private static let lineEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private static let lineDecoder = JSONDecoder()
}

/// One entry of `TapeStore.notes(in:)`: a note, and the checkpoint whose round consumed it
/// (nil while it is still queued for the next round).
public struct TapeNote: Equatable, Sendable, Identifiable {
    public var note: PlanNote
    public var consumedBy: Int?
    public var id: UUID { note.id }
    public init(note: PlanNote, consumedBy: Int?) {
        self.note = note
        self.consumedBy = consumedBy
    }
}
