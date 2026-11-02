import Foundation

/// Decides the round engine's next move. Stateless on purpose: every call recomputes the
/// full planned sequence from `config` plus the tape's `extraRefinement`/`extraPolish`, then
/// locates the head checkpoint's `(stage, round)` within it and returns the successor. That
/// recomputation — rather than caching a plan the moment a tape starts — is what makes a
/// `.extend` issued mid-refine lengthen the stage and move its major checkpoint to the new
/// last round, while the same command issued after refine has already finished does nothing:
/// the head's position in the freshly rebuilt sequence is unchanged either way. A `.trim`
/// shortens the stage the same way, from the other end.
public enum TapePlanner {
    /// The full stage/round/major sequence a config (with the tape's current extensions and
    /// send-backs) plans to run, ending at release review. Not part of the public interface —
    /// `next`, `upcoming` and `planned` read it, expressed once so the ordering lives in one place.
    private static func sequence(config: RoundConfig, tape: Tape) -> [PlannedRound] {
        let (extraRefinement, extraPolish) = (tape.extraRefinement, tape.extraPolish)
        var seq: [PlannedRound] = [PlannedRound(stage: .draft, round: 0, major: true)]

        if config.synthesizer != nil {
            seq.append(PlannedRound(stage: .synthesis, round: 0, major: true))
        }

        let refineTotal = config.reviewer != nil ? config.refinementCap + extraRefinement : 0
        if refineTotal > 0 {
            for round in 1...refineTotal {
                seq.append(PlannedRound(stage: .refine, round: round, major: round == refineTotal,
                                        crossCheck: RoundParticipants.crossChecks(round: round, of: refineTotal, config: config)))
            }
        }

        seq.append(PlannedRound(stage: .encode, round: 0, major: true))

        let polishTotal = config.polisher != nil ? config.polishCap + extraPolish : 0
        if polishTotal > 0 {
            for round in 1...polishTotal {
                seq.append(PlannedRound(stage: .polish, round: round, major: round == polishTotal))
            }
        }

        // Both rounds are seated by the polisher; planning them without one would run the tape
        // to encode and then pause on a seat a `.shaping` intake can no longer fill.
        if config.freshEyesAndDedup && config.polisher != nil {
            // They follow the last polish round in the polisher's rotation (`RoundConfig.polishers`).
            seq.append(PlannedRound(stage: .freshEyes, round: 0, major: false, rotation: polishTotal))
            seq.append(PlannedRound(stage: .dedup, round: 0, major: true, rotation: polishTotal + 1))
        }

        // Each send-back (spec §7.5): its review checkpoint, then exactly one Revise round —
        // after everything planned, which never runs again. A send-back the human replaced with
        // a later one is superseded wherever it stopped: a Revise round that never landed is
        // dropped, and so is a review checkpoint that never landed once the tape has reached it
        // (it failed, and the human sent back again from review). Planning either would put it
        // between the head and the new send-back, and play would rerun what was replaced. A
        // landed review checkpoint stays: `next` finds the head by it.
        let landed = { (stage: Stage) in Set(tape.checkpoints.filter { $0.stage == stage }.map(\.round)) }
        let (reviewed, revised) = (landed(.yourReview), landed(.revise))
        let last = tape.revisions.map(\.number).max()
        for revision in tape.revisions {
            let k = revision.number
            // Reached: the head is this review checkpoint or a round before it in the sequence.
            let reached = reviewed.contains(k)
                || tape.head.map { head in seq.contains { $0.stage == head.stage && $0.round == head.round } } ?? false
            let superseded = k != last && !revised.contains(k) && reached
            if !superseded || reviewed.contains(k) { seq.append(PlannedRound(stage: .yourReview, round: k, major: false)) }
            if !superseded { seq.append(PlannedRound(stage: .revise, round: k, major: true)) }
        }

        return seq
    }

    /// The whole sequence the tape plans NOW (its extend/trim counters folded in) — what the
    /// Rounds editor's timeline draws its chips from, so the strip shows the rounds the runner
    /// walks and not a second reckoning of them.
    public static func plannedRounds(config: RoundConfig, tape: Tape) -> [PlannedRound] {
        sequence(config: config, tape: tape)
    }

    /// The next round to run given what exists, or nil when the tape has reached release
    /// review.
    public static func next(after tape: Tape, config: RoundConfig) -> PlannedRound? {
        let seq = sequence(config: config, tape: tape)
        guard let head = tape.head else { return seq.first }
        // Match on (stage, round), not array position — an `.extend` that landed after `head`
        // ran only inserts rounds later in the same stage, so `head`'s tuple still identifies
        // the same slot in the rebuilt sequence and the walk resumes forward from there.
        guard let index = seq.firstIndex(where: { $0.stage == head.stage && $0.round == head.round }) else {
            // The config changed out from under an in-progress tape (e.g. `polishCap` edited
            // down below a round the head already ran) so `head` no longer appears in the
            // rebuilt sequence at all. There's no sound "next round" to resume with — guessing
            // one could replay or skip work — so this deliberately fails safe to release
            // review rather than guessing; a human looking at a stale tape is expected to
            // notice and decide, not have the runner push forward on a sequence that no
            // longer matches what already happened.
            return nil
        }
        let nextIndex = index + 1
        return nextIndex < seq.count ? seq[nextIndex] : nil
    }

    /// Every round still to run after the head, in order — the round in flight first, carrying
    /// the `crossCheck` it started with (persisted in `roundInProgress`) rather than what the
    /// sequence would decide now: an extend that moved "last" mid-round doesn't change what the
    /// running round is doing. `major` stays the planned one, as `planned` gives the runner.
    /// Empty when the head is no longer in the sequence, the same fail-safe as `next`.
    public static func upcoming(after tape: Tape, config: RoundConfig) -> [PlannedRound] {
        let seq = sequence(config: config, tape: tape)
        let start: Int
        if let head = tape.head {
            guard let index = seq.firstIndex(where: { $0.stage == head.stage && $0.round == head.round }) else { return [] }
            start = index + 1
        } else {
            start = 0
        }
        return seq[start...].map { round in
            guard let running = tape.roundInProgress, running.stage == round.stage, running.round == round.round else { return round }
            var started = round
            started.crossCheck = running.crossCheck
            return started
        }
    }

    /// `(stage, round)` as the tape plans it NOW — nil when it isn't in the sequence. The runner
    /// takes a landing checkpoint's `major` from here rather than from the round as it was planned
    /// at its start: an extend or trim that landed mid-round moved the stage's last round, and the
    /// board (which replays this sequence) already shows the new one as the major stop.
    public static func planned(stage: Stage, round: Int, tape: Tape, config: RoundConfig) -> PlannedRound? {
        sequence(config: config, tape: tape)
            .first { $0.stage == stage && $0.round == round }
    }

    /// Whether stopping right after `checkpoint` satisfies `target`.
    public static func satisfies(_ target: TapeTarget, after checkpoint: Checkpoint, nextRound: PlannedRound?) -> Bool {
        switch target {
        case .none: true
        case .nextMinor: true
        case .nextMajor: checkpoint.major
        case .review: nextRound == nil
        }
    }

    /// Fold one command into the tape (target / pause / extend / trim / notes). `.stop` is
    /// handled by the runner, not here — folding it into the tape would race the runner's own
    /// shutdown write. `config` is needed only by `.trim`, to know how many rounds the stage
    /// plans; without it a trim is ignored rather than guessed at.
    public static func apply(_ c: TapeCommand, to tape: inout Tape, config: RoundConfig? = nil) {
        switch c {
        case .step:
            tape.target = .nextMinor
            clearTerminalStatus(&tape)
        case .nextMajor:
            tape.target = .nextMajor
            clearTerminalStatus(&tape)
        case .toReview:
            tape.target = .review
            clearTerminalStatus(&tape)
        case .pause:
            // The runner finishes the round already in flight, then stops on its own —
            // dropping the target to `.none` is the only signal it needs.
            tape.target = .none
        case .stop:
            break
        case .note(let note):
            tape.pendingNotes.append(note)
        case .removeNote(let id):
            // Only a pending note can be withdrawn: one a round already consumed is part of
            // that round's record, and the prompt it shaped can't be taken back.
            tape.pendingNotes.removeAll { $0.id == id }
        case .setNoteKind(let id, let kind):
            // Only a pending note: a consumed one is the record of what a round read, and no
            // later round reads it again, so retyping it would change nothing but the record.
            if let i = tape.pendingNotes.firstIndex(where: { $0.id == id }), tape.pendingNotes[i].accepts(kind: kind) {
                tape.pendingNotes[i].kind = kind
            }
        case .editPlan, .applyThreadDiff, .withdrawThreadEdit:
            // A file, not tape state: the runner writes it (`TapeStore.writeUserEdits`), since
            // this function only folds a command into the tape value.
            break
        case .extend(let stage, let by):
            switch stage {
            case .refine: tape.extraRefinement += by
            case .polish: tape.extraPolish += by
            default: break
            }
        case .trim(let stage, let by):
            guard let config, by > 0 else { return }
            trim(stage, by: by, tape: &tape, config: config)
        case .revise(let revision):
            // A send-back reopens a tape that reached review: one review checkpoint and one Revise
            // round, then review again — so it clears `.reachedReview` too, and aims at review.
            // Callers number it `nextRevisionNumber`; one reusing a number is refused
            // (`reviseRefusal`), and the runner reports it rather than run a stale send-back.
            guard reviseRefusal(revision, on: tape) == nil else { return }
            tape.revisions.append(revision)
            tape.target = .review
            switch tape.status {
            case .reachedReview, .paused, .stopped, .failed: tape.status = .idle
            case .idle, .running: break
            }
        }
    }

    /// The number a new send-back must carry: one past every revision on the tape.
    public static func nextRevisionNumber(_ tape: Tape) -> Int { (tape.revisions.map(\.number).max() ?? 0) + 1 }

    /// Why `apply` ignores `revision`, or nil when it takes it: a number already on the tape
    /// names a send-back whose checkpoints may have landed, and the planner keys rounds on it.
    public static func reviseRefusal(_ revision: Revision, on tape: Tape) -> String? {
        guard tape.revisions.contains(where: { $0.number == revision.number }) else { return nil }
        return "send-back \(revision.number) is already on the tape; a new one must be numbered \(nextRevisionNumber(tape))"
    }

    /// Takes up to `by` unstarted rounds off the end of `stage`. Never below the rounds already
    /// on the tape plus the one in flight: those are paid for, and a head missing from the
    /// rebuilt sequence would send `next` to release review. Trimming to exactly that count ends
    /// the stage after the current round (and makes it the major); to zero before the stage
    /// starts, skips it. Folded against the tape it is applied to, so the runner's watcher
    /// re-reading mid-round can't take away the round it is running.
    private static func trim(_ stage: Stage, by: Int, tape: inout Tape, config: RoundConfig) {
        let (cap, seated): (Int, Bool)
        switch stage {
        case .refine: (cap, seated) = (config.refinementCap, config.reviewer != nil)
        case .polish: (cap, seated) = (config.polishCap, config.polisher != nil)
        default: return
        }
        guard seated else { return }
        let extra = stage == .refine ? tape.extraRefinement : tape.extraPolish
        let ran = tape.checkpoints.filter { $0.stage == stage }.map(\.round).max() ?? 0
        let inFlight = tape.roundInProgress.flatMap { $0.stage == stage ? $0.round : nil } ?? 0
        let planned = max(0, cap + extra)
        let total = max(max(ran, inFlight), planned - by)
        guard total < planned else { return }
        if stage == .refine { tape.extraRefinement = total - cap } else { tape.extraPolish = total - cap }
    }

    /// A fresh target only clears a *stopped-for-a-reason* status — `.paused`, `.stopped` or
    /// `.failed` — back to `.idle` so the runner picks it back up. `.running` and
    /// `.reachedReview` are left alone; they're not stuck, so there's nothing to clear.
    private static func clearTerminalStatus(_ tape: inout Tape) {
        switch tape.status {
        case .paused, .stopped, .failed: tape.status = .idle
        case .idle, .running, .reachedReview: break
        }
    }
}
