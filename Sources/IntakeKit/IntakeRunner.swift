import Foundation
import Darwin

/// Runs one intake's tape toward its target: folds in `commands.jsonl`, runs `RoundExecutor`
/// rounds with a command watcher alongside, and writes each checkpoint. Restartable by design —
/// everything it needs to resume is in `tape.json`, so the detached `flightdeck intake run`
/// process can die at any point and a fresh one picks up where it left off.
///
/// Reads `intake.json` but never writes it: the app owns that file, and a second writer in
/// another process would race it.
public struct IntakeRunner: Sendable {
    private let root: URL
    private let intakeID: UUID
    private let executor: RoundExecutor
    private let environment: [String: String]
    private let pollInterval: Duration
    private let now: @Sendable () -> Date
    private let hooks: Hooks
    /// Runs `git merge-file` for `carryEditsForward` — injectable so a test can make the merge
    /// tool fail.
    private let mergeRunner: CommandRunner

    /// Test seams, internal on purpose. Each exists because the moment it exposes can't be
    /// observed from outside without racing the runner: recovery's kill (ordering "adopt"
    /// against "recover"), the instant before the final save (a command landing as the runner
    /// exits), and the checkpoint's own tape save (failing it alone, after the files landed).
    struct Hooks: Sendable {
        var killGroup: @Sendable (Int32) -> Void = { _ = killpg($0, SIGKILL) }
        var beforeCheckpointSave: @Sendable () throws -> Void = {}
        var beforeFinalSave: @Sendable () -> Void = {}
    }

    public init(root: URL, intakeID: UUID, executor: RoundExecutor, environment: [String: String],
                pollInterval: Duration = .seconds(1), now: @escaping @Sendable () -> Date = Date.init,
                mergeRunner: CommandRunner = SystemCommandRunner()) {
        self.init(root: root, intakeID: intakeID, executor: executor, environment: environment,
                  pollInterval: pollInterval, now: now, hooks: Hooks(), mergeRunner: mergeRunner)
    }

    init(root: URL, intakeID: UUID, executor: RoundExecutor, environment: [String: String],
         pollInterval: Duration, now: @escaping @Sendable () -> Date, hooks: Hooks,
         mergeRunner: CommandRunner = SystemCommandRunner()) {
        self.mergeRunner = mergeRunner
        self.root = root
        self.intakeID = intakeID
        self.executor = executor
        self.environment = environment
        self.pollInterval = pollInterval
        self.now = now
        self.hooks = hooks
    }

    /// Runs until the target is satisfied, the tape pauses/fails/stops, or reaches review.
    /// Returns the final status. The tape write that records it is the last thing this does, so
    /// a watcher that sees a terminal status can treat the runner as gone.
    ///
    /// - One runner per intake: an exclusive `flock` on `<intake>/runner.lock` is taken before
    ///   anything else. A runner that finds it held returns the tape's current status (the
    ///   holder's) without writing anything — a double spawn must not have two loops writing
    ///   one tape, nor the loser's exit clearing the winner's heartbeat.
    /// - No `intake.json` at all returns `.failed` without touching disk: adopting would create
    ///   the directory, and a `tape.json`, for an intake that doesn't exist.
    /// - Cancelling the calling task (a signal: logout, reboot, a daemon reap) kills the round's
    ///   children but writes nothing terminal: the tape keeps `.running` and `roundInProgress`,
    ///   with only the heartbeat cleared, so the app sees a dead runner, respawns it, and
    ///   recovery reruns the round. `.stopped` is reserved for a ⏹ in `commands.jsonl` — a
    ///   shutdown that read as the human's stop would never resume.
    public func run() async -> RunnerStatus {
        let intakes = IntakeStore(root: root)
        let directory = intakes.directory(for: intakeID)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("intake.json").path) else {
            return .failed
        }
        let store = TapeStore(intakeDirectory: directory)
        guard let lock = RunnerLock(directory: directory) else { return store.loadTape().status }
        // Loaded under the lock, so it's never a copy another runner is still writing.
        let keeper = TapeKeeper(store: store, now: now, hooks: hooks)
        var (status, final) = await drive(keeper, intakes)
        while !final {
            // A command appended after the loop's last read but before the final save is stranded:
            // the app saw a live heartbeat and didn't spawn. Re-check AFTER unlocking, so a
            // command that lands later still finds either us here or a fresh runner the app spawns
            // on seeing the cleared heartbeat — which can take the lock we just dropped.
            lock.release()
            let acked = await keeper.tape.ackedCommandSeq
            guard !Task.isCancelled, !store.commands(after: acked).isEmpty, lock.acquire() else { return status }
            await keeper.reload()
            (status, final) = await drive(keeper, intakes)
        }
        return status
    }

    /// One adopt → recover → rounds → final-save pass over the tape. `final` is set only for an
    /// unusable intake: it never reads a command, and no command can fix it, so re-driving on an
    /// unacked one would spin forever.
    private func drive(_ keeper: TapeKeeper, _ intakes: IntakeStore) async -> (status: RunnerStatus, final: Bool) {
        // The FIRST tape write, before anything else reads or changes state: the app treats a
        // live runner socket without a fresh heartbeat as suspect, so a runner busy recovering
        // (or failing on a bad intake) must already look like the tape's owner.
        await keeper.adopt(pid: getpid())

        let intake: Intake
        let config: RoundConfig
        do {
            intake = try intakes.load(id: intakeID)
            guard let c = intake.roundConfig else { throw MissingConfig() }
            config = c
        } catch {
            let detail = error is MissingConfig ? "the intake has no round config" : "could not read the intake: \(error)"
            return (await keeper.finish(.failed, diagnosis: Diagnosis(category: .harnessError, detail: detail,
                                                                      action: "Discard this intake and capture it again with a different fidelity.")),
                    true)
        }
        return (await rounds(keeper, intake: intake, config: config), false)
    }

    /// Recovery, then rounds until something ends the pass; always returns via `finish`.
    private func rounds(_ keeper: TapeKeeper, intake: Intake, config: RoundConfig) async -> RunnerStatus {
        var rerunNote = await keeper.recoverInterruptedRound()
        var intake = intake, config = config
        while true {
            if Task.isCancelled { return await keeper.abandon() }
            // The config is read again before every round: the app saves edits to the stages that
            // have not started while a round runs (`ShapingEdit`), and they apply from the next
            // round on. An intake.json that will not read keeps the config this pass already had.
            if let fresh = try? IntakeStore(root: root).load(id: intakeID), let c = fresh.roundConfig {
                intake = fresh
                config = c
            }
            if await keeper.applyCommands(config: config) { return await keeper.finish(.stopped) }
            let tape = await keeper.tape
            switch tape.status {
            // Only a fresh ▶/⏭/⏩ clears these (`TapePlanner.apply`); a runner relaunched
            // without one must not quietly retry a failure or undo a ⏹.
            case .failed, .stopped: return await keeper.finish(tape.status)
            case .idle, .running, .paused, .reachedReview: break
            }
            guard let next = TapePlanner.next(after: tape, config: config) else { return await keeper.finish(.reachedReview) }
            // A reached target is spent (set to `.none`) in the same write as the checkpoint that
            // reached it, so `.none` is the only "stop here" signal and it survives a restart.
            if tape.target == .none { return await keeper.finish(tape.checkpoints.isEmpty ? .idle : .paused) }

            let started = await keeper.startRound(next)
            let inputs = RoundInputs(intake: intake, config: config, tape: started, store: keeper.store,
                                     project: URL(fileURLWithPath: intake.projectPath, isDirectory: true),
                                     environment: environment,
                                     accounts: RunnerAccounts.load(from: keeper.store.intakeDirectory), now: now)
            let executor = self.executor
            let round = Task { try await executor.run(next, inputs) }
            let watcher = Task { [pollInterval, config] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: pollInterval)
                    if Task.isCancelled { return }
                    // The heartbeat rides on every poll, so it keeps moving through a round of
                    // any length — the app calls a runner dead once it is 10 s stale.
                    if await keeper.applyCommands(config: config, heartbeat: true) {
                        round.cancel()
                        return
                    }
                }
            }
            // Both are unstructured tasks, so cancelling `run()`'s task wouldn't reach them on
            // its own — the round's children would outlive a runner told to shut down.
            let result = await withTaskCancellationHandler {
                await round.result
            } onCancel: {
                round.cancel()
                watcher.cancel()
            }
            watcher.cancel()
            await watcher.value

            switch result {
            case .failure:
                // `RoundExecutor.run` throws only `CancellationError`: ⏹, or `run()` itself
                // cancelled. Its children are already killed (`CommandRunner`'s process-group
                // cancel), and nothing from the round is checkpointed. Only the ⏹ is a stop.
                if await keeper.stopRequested { return await keeper.finish(.stopped) }
                return await keeper.abandon()
            case .success(.paused(let diagnosis, _)):
                // A child killed by ⏹ can surface as a failed seat rather than a cancellation;
                // that's still the human's stop, not a failure to diagnose — and one killed by
                // our own shutdown is neither, so the round is left to rerun.
                if await keeper.stopRequested { return await keeper.finish(.stopped) }
                if Task.isCancelled { return await keeper.abandon() }
                return await keeper.finish(.failed, diagnosis: diagnosis)
            case .success(.checkpoint(var cp, var files)):
                if rerunNote {
                    cp.record.note = ["rerun after interruption", cp.record.note].compactMap { $0 }.joined(separator: "\n\n")
                }
                await carryEditsForward(&cp, &files, keeper)
                do {
                    try await keeper.writeCheckpoint(cp, files: files, config: config)
                } catch {
                    return await keeper.finish(.failed, diagnosis: Diagnosis(
                        category: .harnessError, detail: "Could not save checkpoint \(cp.id): \(error)",
                        action: "Check the disk has space and the intake folder is writable, then retry the round."))
                }
                rerunNote = false
                // A ⏹ that landed after the round had already finished: the work is kept (it
                // completed cleanly), but nothing further runs.
                if await keeper.stopRequested { return await keeper.finish(.stopped) }
            }
        }
    }

    /// The maintainer edits while agents work: an edit to the head that lands mid-round is on a
    /// checkpoint this round's result is about to replace as head, and only the head feeds the
    /// next round — so without this the edit would reach no round at all. It is three-way
    /// merged (`PlanLayers.carryForward`) onto the new plan and rides in `files` as the new
    /// checkpoint's `plan.user.md`, landing in the same atomic checkpoint write. A conflict, or
    /// a merge tool that couldn't run, writes nothing to the new head: the edit stays where it
    /// was, and the record's `editConflict` points the human back at it.
    private func carryEditsForward(_ cp: inout Checkpoint, _ files: inout [String: Data], _ keeper: TapeKeeper) async {
        guard let carry = await keeper.carryCandidate(), let ours = files[PlanLayers.generatedName] else { return }
        let note: String
        switch await PlanLayers.carryForward(ours: String(decoding: ours, as: UTF8.self), base: carry.base,
                                             theirs: carry.theirs, runner: mergeRunner, environment: environment,
                                             scratch: keeper.store.workDirectory().appendingPathComponent("carry", isDirectory: true)) {
        case .merged(let plan):
            guard Data(plan.utf8) != ours else { return }
            files[PlanLayers.userName] = Data(plan.utf8)
            // The threads whose accepts landed mid-round ride with their edit (A-I2): without them
            // the next round would see the change as the human's and never name its thread.
            if !carry.sources.isEmpty, let data = try? IntakeJSON.encoder.encode(carry.sources) {
                files[keeper.store.threadEditSourcesURL(checkpoint: cp.id).lastPathComponent] = data
            }
            let n = PlanLayers.userDiff(generated: carry.base, edited: carry.theirs).count
            note = "Carried your \(n) edit\(n == 1 ? "" : "s") forward from checkpoint \(carry.checkpoint)."
        case .conflicted:
            cp.record.editConflict = carry.checkpoint
            note = "Your edits to checkpoint \(carry.checkpoint) conflicted with this round; open \(carry.checkpoint) to reapply."
        }
        cp.record.note = [cp.record.note, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private struct MissingConfig: Error {}
}

/// The one place `tape.json` is mutated and saved. The main loop and the command watcher run
/// concurrently; with each holding its own copy, whichever saved second would silently undo
/// the other's write (an acked command replayed, a heartbeat rolled back). Every change here
/// is applied to the in-memory tape and saved from it, so a save is never of a stale copy.
private actor TapeKeeper {
    let store: TapeStore
    private let now: @Sendable () -> Date
    private let hooks: IntakeRunner.Hooks
    private(set) var tape: Tape
    private(set) var stopRequested = false
    /// The head plan checkpoint the round in flight read, and the effective plan it read there
    /// — the base a mid-round edit is carried forward from (see `carryCandidate`).
    /// The thread sources already in that plan (`plan.user.threads.json`): a source recorded
    /// after them is an accept that landed mid-round, carried forward with its edit.
    private var roundInput: (checkpoint: Int, plan: String, sources: [ThreadEditSource])?

    init(store: TapeStore, now: @escaping @Sendable () -> Date, hooks: IntakeRunner.Hooks) {
        self.store = store
        self.now = now
        self.hooks = hooks
        self.tape = store.loadTape()
    }

    /// Re-reads the tape after the lock was dropped and retaken — another runner may have
    /// held it in between, so the in-memory copy can't be trusted any more.
    func reload() {
        tape = store.loadTape()
    }

    func adopt(pid: Int32) {
        stopRequested = false
        tape.runnerPID = pid
        tape.heartbeat = now()
        save()
    }

    /// A tape with `roundInProgress` set means the previous runner died mid-round. Its children
    /// may still be running — they were each their own process-group leader, so a parent's
    /// death didn't take them with it — and their output can't be trusted, so they are killed
    /// and the round reruns from scratch. Returns whether there was such a round.
    func recoverInterruptedRound() -> Bool {
        guard let round = tape.roundInProgress else { return false }
        let prefix = "\(round.stage.rawValue)-\(round.round)-"
        let runs = store.intakeDirectory.appendingPathComponent("runs", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            guard let data = try? Data(contentsOf: runs.appendingPathComponent(name).appendingPathComponent("run.json")),
                  let run = try? IntakeJSON.decoder.decode(RunRecord.self, from: data),
                  run.finished == nil, let pid = run.pid, kill(pid, 0) == 0 else { continue }
            // Accepted risk: after a reboot (or a very long outage) this pid may belong to an
            // unrelated process. `killpg` narrows it — it only lands if that pid now leads a
            // process group — but can't rule it out; the alternative, leaving a live harness
            // child editing `work/` under the rerun, is the worse failure.
            hooks.killGroup(pid)
        }
        // The interrupted round's work is thrown away, so is its start: the rerun gets its own.
        tape.roundInProgress = nil
        tape.roundStartedAt = nil
        save()
        return true
    }

    /// Folds every command after `ackedCommandSeq` into the tape and acks it, in one save.
    /// Returns true when one of them was ⏹ — the caller decides what stopping means where it is.
    /// `config` is what a trim is clamped against (`TapePlanner.apply`).
    func applyCommands(config: RoundConfig, heartbeat: Bool = false) -> Bool {
        let fresh = store.commands(after: tape.ackedCommandSeq)
        var stop = false
        for envelope in fresh {
            switch envelope.command {
            case .stop:
                stop = true
                tape.target = .none
            case .revise(let revision) where TapePlanner.reviseRefusal(revision, on: tape) != nil:
                // A reused number is ignored, not run: said on stderr, the runner's log.
                let why = TapePlanner.reviseRefusal(revision, on: tape) ?? ""
                FileHandle.standardError.write(Data("IntakeRunner: ignored command \(envelope.seq): \(why)\n".utf8))
            case .step, .nextMajor, .toReview, .revise:
                // ⏹ then a fresh ▶ (or a send-back, which plays to review) in the same batch:
                // the later command wins.
                stop = false
                TapePlanner.apply(envelope.command, to: &tape)
            case .pause, .note, .removeNote, .setNoteKind, .extend, .trim:
                TapePlanner.apply(envelope.command, to: &tape, config: config)
            case .editPlan(let checkpoint, let markdown):
                if applyEdit(checkpoint: checkpoint, markdown: markdown) {
                    let threads = ThreadStore(intakeDirectory: store.intakeDirectory)
                    try? store.pruneThreadEdits(checkpoint: checkpoint, markdown: markdown) { threads.diff($0.thread, $0.diff) }
                }
            case .applyThreadDiff(let thread, let diff, let checkpoint, let markdown):
                // The payload is exactly `editPlan`'s — the whole edited plan for one checkpoint
                // — and so is the effect: the human accepted the text, so it is their edit. It
                // also records which thread and diff it came from, so the next round can name
                // the thread whose decision explains the edit (spec §11).
                if applyEdit(checkpoint: checkpoint, markdown: markdown) {
                    try? store.recordThreadEdit(checkpoint: checkpoint, ThreadEditSource(thread: thread, diff: diff))
                }
            case .withdrawThreadEdit(let thread, let diff, let checkpoint):
                try? store.withdrawThreadEdit(checkpoint: checkpoint, ThreadEditSource(thread: thread, diff: diff))
            }
            tape.ackedCommandSeq = envelope.seq
        }
        if stop { stopRequested = true }
        if heartbeat { tape.heartbeat = now() }
        if heartbeat || !fresh.isEmpty { save() }
        return stop
    }

    /// Stores the human's edit as the checkpoint's `plan.user.md` — the runner writes it because
    /// the runner owns `checkpoints/`. Applied the moment it's read, even mid-round: the round
    /// in flight already read its plan and is unaffected, and the edit is on disk for the app
    /// to show at once. An edit naming a checkpoint that isn't on the tape (one a ⏹ discarded,
    /// or never written) has nowhere to go and is dropped. Best effort, like `save`: a failed
    /// write can't pause anything from inside the command watcher; the app sees no layer and
    /// the human can save again.
    /// Returns whether the edit was written.
    @discardableResult
    private func applyEdit(checkpoint: Int, markdown: String) -> Bool {
        guard tape.checkpoints.contains(where: { $0.id == checkpoint }) else { return false }
        do { try store.writeUserEdits(checkpoint: checkpoint, markdown: markdown) } catch { return false }
        return true
    }

    func startRound(_ next: PlannedRound) -> Tape {
        roundInput = store.headPlanCheckpoint(in: tape).flatMap { id in
            store.effectivePlan(checkpoint: id).map { (id, $0, store.threadEditSources(checkpoint: id)) }
        }
        tape.status = .running
        tape.pauseDiagnosis = nil
        tape.roundInProgress = next
        tape.roundStartedAt = now()
        tape.failedAt = nil
        tape.stopFailures = nil
        tape.heartbeat = now()
        save()
        return tape
    }

    /// The human's edits the landing round never saw: the checkpoint it read now has a
    /// different effective plan than the one it read (an edit, or a revert, that landed while it
    /// ran). nil when nothing changed. `base` is what the round read — for a head with no edits
    /// at round start that is its generated `plan.md`; with edits, the edited plan the round
    /// already built on, so only the NEW edits are merged in.
    func carryCandidate() -> (checkpoint: Int, base: String, theirs: String, sources: [ThreadEditSource])? {
        guard let input = roundInput, let now = store.effectivePlan(checkpoint: input.checkpoint),
              now != input.plan else { return nil }
        let fresh = store.threadEditSources(checkpoint: input.checkpoint).filter { !input.sources.contains($0) }
        return (input.checkpoint, input.plan, now, fresh)
    }

    /// Appends the checkpoint, consumes the notes the round used, clears `roundInProgress`
    /// and spends a reached target — all in `writeCheckpoint`'s single tape save, so a crash
    /// leaves either the whole round recorded or none of it.
    func writeCheckpoint(_ cp: Checkpoint, files: [String: Data], config: RoundConfig) throws {
        var cp = cp
        cp.startedAt = cp.startedAt ?? tape.roundStartedAt
        // Major as the tape plans the round now, not as it did when the round started: an
        // extend or trim mid-round moved the stage's last round, and ⏭ must stop where the
        // board says it will.
        cp.major = TapePlanner.planned(stage: cp.stage, round: cp.round, tape: tape, config: config)?.major ?? cp.major
        var next = tape
        for used in cp.record.annotations {
            if let i = next.pendingNotes.firstIndex(where: { $0.id == used.id }) { next.pendingNotes.remove(at: i) }
        }
        next.roundInProgress = nil
        next.roundStartedAt = nil
        next.heartbeat = now()
        var after = next
        after.checkpoints.append(cp)
        if TapePlanner.satisfies(next.target, after: cp, nextRound: TapePlanner.next(after: after, config: config)) {
            next.target = .none
        }
        var files = files
        if let states = Self.blockStates(store) { files[Self.visualsName] = states }
        try store.writeCheckpoint(cp, files: files, into: &next, beforeSave: hooks.beforeCheckpointSave)
        tape = next
        roundInput = nil
    }

    /// `checkpoints/<n>/visuals.json`, relative to the checkpoint.
    static let visualsName = "visuals.json"

    /// Every visual's block state as `visuals/` holds it now (ThreadRunner's, read-only here), for
    /// the checkpoint being written (spec §7: an old plan shows its visuals as they were then).
    /// nil when the intake has none, so a checkpoint without visuals gets no file.
    static func blockStates(_ store: TapeStore) -> Data? {
        let reader = DiskVisualStore(tape: store)
        var states: [VisualID: BlockState] = [:]
        for id in reader.visuals() { states[id] = reader.blockState(id) }
        guard !states.isEmpty else { return nil }
        return try? IntakeJSON.encoder.encode(CheckpointBlockStates(states: states))
    }

    /// The runner's last write: the final status, with `runnerPID` and `heartbeat` cleared so
    /// nothing reads an exited runner as alive.
    ///
    /// A round that fails keeps `roundStartedAt` and gets `failedAt`, so its duration survives
    /// until the next round starts. Every other ending has no round left to time. A relaunched
    /// runner re-finishing an already-failed tape has no round in progress, so it leaves both
    /// timestamps as the failure wrote them.
    func finish(_ status: RunnerStatus, diagnosis: Diagnosis? = nil) -> RunnerStatus {
        // A ⏹ mid-round: what had already failed is read off the round's runs before the round
        // is let go, since no checkpoint will record it (`Tape.stopFailures`).
        if status == .stopped, let round = tape.roundInProgress {
            let failures = store.seatFailures(forRound: round, since: tape.roundStartedAt)
            tape.stopFailures = failures.isEmpty ? nil : failures
        }
        if status == .failed {
            if tape.roundInProgress != nil { tape.failedAt = now() }
        } else {
            tape.roundStartedAt = nil
        }
        tape.status = status
        if let diagnosis { tape.pauseDiagnosis = diagnosis }
        tape.roundInProgress = nil
        tape.runnerPID = nil
        tape.heartbeat = nil
        hooks.beforeFinalSave()
        save()
        return status
    }

    /// The runner's last write when it is shut down rather than told to stop: status and
    /// `roundInProgress` are left exactly as they are — an interrupted round still reads as
    /// in progress, so the next runner's recovery reruns it — and only the heartbeat and pid
    /// go, so the app's controller reads the runner as dead on its next tick and respawns it.
    /// Writing `.stopped` here would make a logout or reboot look like the human's ⏹, and
    /// nothing would ever resume the run.
    func abandon() -> RunnerStatus {
        tape.runnerPID = nil
        tape.heartbeat = nil
        hooks.beforeFinalSave()
        save()
        return tape.status
    }

    /// Best effort: a failed save here (a full disk, a read-only folder) must not crash the
    /// runner — the checkpoint save, the one that matters, reports its failure itself.
    private func save() { try? store.saveTape(tape) }
}

/// The exclusive, non-blocking `flock` on `<intake>/runner.lock` that makes a runner the tape's
/// only writer. `flock` rather than a pid file: the kernel drops it when the process dies, so
/// a crashed runner never leaves a stale lock behind for its restart to second-guess.
private final class RunnerLock: @unchecked Sendable {
    private let fd: Int32

    /// Nil when another runner holds it — or when the lock file can't even be opened, which
    /// stands aside the same way: without the lock, writing the tape isn't safe.
    init?(directory: URL) {
        fd = open(directory.appendingPathComponent("runner.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0, acquire() else { return nil }
    }

    func acquire() -> Bool { flock(fd, LOCK_EX | LOCK_NB) == 0 }
    func release() { flock(fd, LOCK_UN) }
    deinit { if fd >= 0 { close(fd) } }
}
