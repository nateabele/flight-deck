import XCTest
import IntakeKit

/// The Revise round (spec §7.5): never planned on its own, appended once per send-back after
/// whatever the config plans, and preceded by the review checkpoint that carries the amended set.
final class TapePlannerReviseTests: XCTestCase {
    private func revision(_ k: Int, note: String = "split the parser") -> Revision {
        Revision(number: k, note: note, chosen: ["new:t1"], locked: [], droppedSignatures: [])
    }

    /// Every planned round, as the runner would land them.
    private func landed(_ config: RoundConfig, _ tape: Tape = Tape()) -> Tape {
        var tape = tape
        while let round = TapePlanner.next(after: tape, config: config) {
            tape.checkpoints.append(Checkpoint(id: tape.checkpoints.count + 1, parent: tape.head?.id,
                                               stage: round.stage, round: round.round, major: round.major, createdAt: Date()))
        }
        return tape
    }

    func testSequenceAppendsReviewThenRevisePerRevision() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .fullPlan, available: .defaults))
        let planned = TapePlanner.plannedRounds(config: cfg, tape: Tape())
        // Send-back 1 ran to its Revise round; send-back 2 is waiting.
        var tape = landed(cfg)
        tape.revisions = [revision(1)]
        tape = landed(cfg, tape)
        tape.revisions.append(revision(2))
        let rounds = TapePlanner.plannedRounds(config: cfg, tape: tape)
        XCTAssertEqual(Array(rounds.prefix(planned.count)), planned, "the planned rounds are untouched")
        XCTAssertEqual(Array(rounds.dropFirst(planned.count)), [
            PlannedRound(stage: .yourReview, round: 1, major: false),
            PlannedRound(stage: .revise, round: 1, major: true),
            PlannedRound(stage: .yourReview, round: 2, major: false),
            PlannedRound(stage: .revise, round: 2, major: true),
        ])
    }

    func testReviseCommandClearsReachedReview() {
        for status in [RunnerStatus.reachedReview, .paused, .stopped, .failed] {
            var tape = Tape(status: status)
            TapePlanner.apply(.revise(revision(1)), to: &tape)
            XCTAssertEqual(tape.status, .idle, "\(status)")
            XCTAssertEqual(tape.revisions, [revision(1)])
            XCTAssertEqual(tape.target, .review, "one Revise round, then review again")
        }
        var running = Tape(status: .running)
        TapePlanner.apply(.revise(revision(1)), to: &running)
        XCTAssertEqual(running.status, .running)
    }

    /// A command is folded once per seq, but a revision already on the tape is never added twice.
    func testReviseCommandForAKnownRevisionIsNotAppendedTwice() {
        var tape = Tape(status: .reachedReview)
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        TapePlanner.apply(.revise(revision(1, note: "again")), to: &tape)
        XCTAssertEqual(tape.revisions, [revision(1)])
    }

    func testNextAfterDedupWithRevisionIsYourReview() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .fullPlan, available: .defaults))
        var tape = landed(cfg)
        XCTAssertEqual(tape.head?.stage, .dedup)
        XCTAssertNil(TapePlanner.next(after: tape, config: cfg))
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        XCTAssertEqual(TapePlanner.next(after: tape, config: cfg), PlannedRound(stage: .yourReview, round: 1, major: false))
        let after = landed(cfg, tape)
        XCTAssertEqual(after.checkpoints.suffix(2).map(\.stage), [.yourReview, .revise],
                       "exactly one Revise round; fresh eyes and dedup do not run again")
        XCTAssertNil(TapePlanner.next(after: after, config: cfg))
    }

    /// Sketch has no polish and no dedup: its last planned round is encode.
    func testNextAfterSketchEncodeWithRevisionIsYourReview() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .sketch, available: .defaults))
        var tape = landed(cfg)
        XCTAssertEqual(tape.head?.stage, .encode)
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        XCTAssertEqual(TapePlanner.next(after: tape, config: cfg), PlannedRound(stage: .yourReview, round: 1, major: false))
        XCTAssertEqual(TapePlanner.upcoming(after: tape, config: cfg).map(\.stage), [.yourReview, .revise])
    }

    /// A Revise round that failed leaves the review checkpoint as the head. A second send-back
    /// from that review supersedes it: the next round is the new review checkpoint, not the
    /// failed Revise round again.
    func testASecondSendBackAfterAFailedReviseSkipsTheFailedRound() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .sketch, available: .defaults))
        var tape = landed(cfg)
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        let review = try XCTUnwrap(TapePlanner.next(after: tape, config: cfg))
        tape.checkpoints.append(Checkpoint(id: tape.checkpoints.count + 1, parent: tape.head?.id, stage: review.stage,
                                           round: review.round, major: review.major, createdAt: Date()))
        tape.status = .failed
        XCTAssertEqual(TapePlanner.next(after: tape, config: cfg), PlannedRound(stage: .revise, round: 1, major: true),
                       "play reruns the failed Revise round")
        TapePlanner.apply(.revise(revision(2)), to: &tape)
        XCTAssertEqual(TapePlanner.next(after: tape, config: cfg), PlannedRound(stage: .yourReview, round: 2, major: false))
        XCTAssertEqual(TapePlanner.upcoming(after: tape, config: cfg).map(\.stage), [.yourReview, .revise])
    }

    /// The review checkpoint itself failed (its files were missing): the head is still the last
    /// planned round. The next send-back replaces it outright — its review checkpoint runs next,
    /// and the failed one is never retried.
    func testAFailedReviewCheckpointIsSupersededByTheNextSendBack() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .fullPlan, available: .defaults))
        var tape = landed(cfg)
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        tape.status = .failed
        XCTAssertEqual(TapePlanner.next(after: tape, config: cfg), PlannedRound(stage: .yourReview, round: 1, major: false))
        TapePlanner.apply(.revise(revision(TapePlanner.nextRevisionNumber(tape))), to: &tape)
        XCTAssertEqual(tape.revisions.map(\.number), [1, 2])
        XCTAssertEqual(TapePlanner.next(after: tape, config: cfg), PlannedRound(stage: .yourReview, round: 2, major: false))
        XCTAssertEqual(TapePlanner.upcoming(after: tape, config: cfg).map(\.round), [2, 2])
        let after = landed(cfg, tape)
        XCTAssertEqual(after.checkpoints.suffix(2).map(\.stage), [.yourReview, .revise])
        XCTAssertEqual(after.checkpoints.suffix(2).map(\.round), [2, 2])
    }

    /// A reused number is refused with a reason (the runner logs it), never folded silently.
    func testAReusedRevisionNumberIsRefusedWithAReason() {
        var tape = Tape(status: .reachedReview)
        XCTAssertEqual(TapePlanner.nextRevisionNumber(tape), 1)
        XCTAssertNil(TapePlanner.reviseRefusal(revision(1), on: tape))
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        XCTAssertEqual(TapePlanner.nextRevisionNumber(tape), 2)
        let why = TapePlanner.reviseRefusal(revision(1), on: tape)
        XCTAssertEqual(why, "send-back 1 is already on the tape; a new one must be numbered 2")
    }

    /// Extend is for refine and polish only; once the head is a review checkpoint it changes nothing.
    func testExtendOnARevisedTapeLeavesNextAlone() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .fullPlan, available: .defaults))
        var tape = landed(cfg)
        TapePlanner.apply(.revise(revision(1)), to: &tape)
        tape = landed(cfg, tape)
        TapePlanner.apply(.extend(.polish, by: 1), to: &tape)
        XCTAssertNil(TapePlanner.next(after: tape, config: cfg))
    }

    func testOldTapeDecodesWithoutRevisions() throws {
        let old = Data(#"{"checkpoints":[],"target":"none","status":"idle","ackedCommandSeq":0,"extraRefinement":0,"extraPolish":0,"pendingNotes":[]}"#.utf8)
        let tape = try IntakeJSON.decoder.decode(Tape.self, from: old)
        XCTAssertEqual(tape.revisions, [])
        var revised = tape
        revised.revisions = [Revision(number: 1, note: "n", chosen: ["fd-1"], locked: [0, 2],
                                      droppedSignatures: [.addEdge(from: .new("a"), to: .existing("fd-1"), kind: .blocks)])]
        XCTAssertEqual(try IntakeJSON.decoder.decode(Tape.self, from: IntakeJSON.encoder.encode(revised)), revised)
    }

    func testReviseCommandRoundTripsOnTheWire() throws {
        let command = TapeCommand.revise(Revision(number: 2, note: "n", chosen: ["new:t1"], locked: [1],
                                                  droppedSignatures: []))
        let data = try IntakeJSON.encoder.encode(command)
        XCTAssertEqual(try IntakeJSON.decoder.decode(TapeCommand.self, from: data), command)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["kind"] as? String, "revise")
    }

    func testStageRawValuesAreStable() {
        XCTAssertEqual(Stage.yourReview.rawValue, "yourReview")
        XCTAssertEqual(Stage.revise.rawValue, "revise")
        XCTAssertEqual(Array(Stage.allCases.suffix(3)), [.dedup, .yourReview, .revise])
    }

    /// Review checkpoint 1 never landed and the user sent back again: revision 1's rounds are
    /// replaced, not planned a second time before the head.
    func testSupersededRevisionWhoseReviewNeverLandedIsNotPlanned() throws {
        let cfg = try XCTUnwrap(PresetExpansion.config(for: .sketch, available: .defaults))
        var tape = landed(cfg)
        tape.revisions = [revision(1), revision(2)]
        for stage in [Stage.yourReview, .revise] {
            tape.checkpoints.append(Checkpoint(id: tape.checkpoints.count + 1, parent: tape.head?.id,
                                               stage: stage, round: 2, major: stage == .revise, createdAt: Date()))
        }
        let rounds = TapePlanner.plannedRounds(config: cfg, tape: tape)
        XCTAssertEqual(rounds.filter { $0.round == 1 && ($0.stage == .yourReview || $0.stage == .revise) }, [])
        XCTAssertEqual(rounds.suffix(2).map(\.stage), [.yourReview, .revise])
        XCTAssertNil(TapePlanner.next(after: tape, config: cfg))
    }
}
