import XCTest
import IntakeKit

final class TapeStoreTests: XCTestCase {

    func testStopFailuresRoundTripAndAreAbsentFromAnOlderTape() throws {
        var tape = Tape()
        tape.stopFailures = [SeatFailure(run: "draft-0-drafter-0", agent: .codex, detail: "exited 1: x", replacedBy: .claude)]
        let data = try IntakeJSON.encoder.encode(tape)
        XCTAssertEqual(try IntakeJSON.decoder.decode(Tape.self, from: data).stopFailures, tape.stopFailures)
        XCTAssertFalse(String(decoding: try IntakeJSON.encoder.encode(Tape()), as: UTF8.self).contains("stopFailures"))
        XCTAssertNil(try IntakeJSON.decoder.decode(Tape.self, from: IntakeJSON.encoder.encode(Tape())).stopFailures)
    }
    var root: URL!
    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tapes-\(UUID())")
        // The intake's folder, as `IntakeStore` makes it: no store write creates it (A-I1).
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: - tape.json

    func testSaveLoadRoundTrip() throws {
        let store = TapeStore(intakeDirectory: root)
        var tape = Tape.empty
        tape.checkpoints = [Checkpoint(id: 1, stage: .draft, round: 0, major: true, createdAt: Date(timeIntervalSince1970: 1000))]
        tape.target = .nextMajor
        tape.status = .running
        tape.extraRefinement = 1
        tape.pendingNotes = [PlanNote(note: "watch the schema")]
        try store.saveTape(tape)
        XCTAssertEqual(store.loadTape(), tape)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.tapeURL.path))
    }

    /// The round timestamps survive a save/load, and are left out of the JSON when nil — so a
    /// tape written before they existed, and one that never set them, read back identically.
    func testRoundTimestampsRoundTripAndAreOmittedWhenNil() throws {
        let store = TapeStore(intakeDirectory: root)
        // Sub-millisecond inputs through `init`, which rounds them as it does `heartbeat`, or
        // the loaded tape (ISO8601, milliseconds) would not equal the saved one.
        let tape = Tape(checkpoints: [Checkpoint(id: 1, stage: .draft, round: 0, major: true,
                                                 createdAt: Date(timeIntervalSince1970: 1000),
                                                 startedAt: Date(timeIntervalSince1970: 900.123_456))],
                        roundStartedAt: Date(timeIntervalSince1970: 1100.000_4),
                        failedAt: Date(timeIntervalSince1970: 1200))
        try store.saveTape(tape)
        XCTAssertEqual(store.loadTape(), tape)

        try store.saveTape(Tape(checkpoints: [Checkpoint(id: 1, stage: .draft, round: 0, major: true,
                                                         createdAt: Date(timeIntervalSince1970: 1000))]))
        let json = try String(contentsOf: store.tapeURL, encoding: .utf8)
        for key in ["roundStartedAt", "failedAt", "startedAt"] {
            XCTAssertFalse(json.contains(key), "\(key) written as null rather than omitted")
        }
        let loaded = store.loadTape()
        XCTAssertNil(loaded.roundStartedAt)
        XCTAssertNil(loaded.failedAt)
        XCTAssertNil(loaded.checkpoints.first?.startedAt)
    }

    func testCorruptTapeLoadsAsEmpty() throws {
        let store = TapeStore(intakeDirectory: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: store.tapeURL)
        XCTAssertEqual(store.loadTape(), .empty)
    }

    func testMissingTapeLoadsAsEmpty() {
        let store = TapeStore(intakeDirectory: root)
        XCTAssertEqual(store.loadTape(), .empty)
    }

    // MARK: - runs/<run>/activity.json

    /// Keyed by run directory name, and only this round's: `refine-1-` must not also pick up
    /// `refine-10-…`, and a run with no (or a torn) activity.json is simply absent.
    func testActivitiesForRoundReadsOnlyThatRoundsRuns() throws {
        let store = TapeStore(intakeDirectory: root)
        let at = Date(timeIntervalSince1970: 1000)
        func put(_ run: String, _ activity: SeatActivity?) throws {
            let dir = store.runDirectory(run)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let activity { try IntakeJSON.encoder.encode(activity).write(to: dir.appendingPathComponent("activity.json")) }
        }
        var reviewer = SeatActivity(agent: .claude, startedAt: at)
        reviewer.action = ActivityAction(verb: "Reading", object: "plan.md")
        let integrator = SeatActivity(agent: .codex, startedAt: at)
        try put("refine-1-reviewer", reviewer)
        try put("refine-1-integrator", integrator)
        try put("refine-10-reviewer", SeatActivity(agent: .codex, startedAt: at))
        try put("draft-1-drafter-0", SeatActivity(agent: .codex, startedAt: at))
        try put("refine-1-reviewer-correction", nil)
        try Data("{".utf8).write(to: store.runDirectory("refine-1-reviewer-correction").appendingPathComponent("activity.json"))

        let found = store.activities(forRound: PlannedRound(stage: .refine, round: 1, major: false))
        XCTAssertEqual(found, ["refine-1-reviewer": reviewer, "refine-1-integrator": integrator])
        XCTAssertEqual(TapeStore(intakeDirectory: root.appendingPathComponent("none"))
            .activities(forRound: PlannedRound(stage: .draft, round: 0, major: true)), [:])
    }

    // MARK: - commands.jsonl

    func testAppendCommandAssignsSequentialSeq() throws {
        let store = TapeStore(intakeDirectory: root)
        XCTAssertEqual(try store.appendCommand(.step), 1)
        XCTAssertEqual(try store.appendCommand(.nextMajor), 2)
        XCTAssertEqual(try store.appendCommand(.pause), 3)
    }

    func testCommandsAfterSeqReturnsOnlyLater() throws {
        let store = TapeStore(intakeDirectory: root)
        _ = try store.appendCommand(.step)
        _ = try store.appendCommand(.nextMajor)
        _ = try store.appendCommand(.toReview)
        let after = store.commands(after: 1)
        XCTAssertEqual(after.map(\.seq), [2, 3])
        XCTAssertEqual(after.map(\.command), [.nextMajor, .toReview])
    }

    func testAnnotateAndExtendRoundTripThroughCommandsFile() throws {
        let store = TapeStore(intakeDirectory: root)
        _ = try store.appendCommand(.annotate("watch the schema"))
        _ = try store.appendCommand(.extend(.refine, by: 2))
        let commands = store.commands(after: 0).map(\.command)
        XCTAssertEqual(commands, [.annotate("watch the schema"), .extend(.refine, by: 2)])
    }

    func testTrimRoundTripsThroughCommandsFile() throws {
        let store = TapeStore(intakeDirectory: root)
        _ = try store.appendCommand(.trim(.polish, by: 1))
        _ = try store.appendCommand(.extend(.refine, by: 1))
        XCTAssertEqual(store.commands(after: 0).map(\.command), [.trim(.polish, by: 1), .extend(.refine, by: 1)])
        let line = try String(contentsOf: store.commandsURL, encoding: .utf8).split(separator: "\n").first.map(String.init)
        XCTAssertEqual(line.flatMap { $0.contains("\"kind\":\"trim\"") }, true, "a flat kind, like every other command")
    }

    /// A kind this build doesn't know — what an older build sees when a newer one queued a trim
    /// — is skipped like a torn line rather than failing the read, and its seq still counts, so
    /// the next append can't reuse it (a runner that acked past it would never read the reuse).
    func testUnknownCommandKindIsSkippedAndItsSeqIsNotReused() throws {
        let store = TapeStore(intakeDirectory: root)
        _ = try store.appendCommand(.step)
        let handle = try FileHandle(forWritingTo: store.commandsURL)
        handle.seekToEndOfFile()
        handle.write(Data("{\"seq\":2,\"command\":{\"kind\":\"teleport\",\"stage\":\"refine\"}}\n".utf8))
        try handle.close()
        XCTAssertEqual(store.commands(after: 0).map(\.command), [.step])
        XCTAssertEqual(try store.appendCommand(.pause), 3)
        XCTAssertEqual(store.commands(after: 0).map(\.seq), [1, 3])
    }

    func testTornFinalLineIsSkippedNotFatal() throws {
        let store = TapeStore(intakeDirectory: root)
        _ = try store.appendCommand(.step)
        _ = try store.appendCommand(.nextMajor)
        // Simulate a crash mid-append: a partial, unterminated line with no trailing newline.
        let handle = try FileHandle(forWritingTo: store.commandsURL)
        handle.seekToEndOfFile()
        handle.write(Data("{\"seq\":3,\"comman".utf8))
        try handle.close()

        let all = store.commands(after: 0)
        XCTAssertEqual(all.map(\.seq), [1, 2])

        // The store must still be usable after the torn line — the next append picks up
        // seq 3, not seq 4, because the torn line never counted as a real command.
        XCTAssertEqual(try store.appendCommand(.pause), 3)

        // And the append must have closed out the torn line with its own newline first —
        // otherwise this command would be glued onto "...comman" and fail to decode, silently
        // losing a pause/stop the caller just asked for.
        let afterAppend = store.commands(after: 0)
        XCTAssertEqual(afterAppend.map(\.seq), [1, 2, 3])
        XCTAssertEqual(afterAppend.map(\.command), [.step, .nextMajor, .pause])
    }

    func testCommandsFileHasOneLinePerCommand() throws {
        let store = TapeStore(intakeDirectory: root)
        _ = try store.appendCommand(.step)
        _ = try store.appendCommand(.annotate("note"))
        let text = try String(contentsOf: store.commandsURL, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 2)
    }

    // MARK: - checkpoints

    func testWriteCheckpointWritesFilesBeforeUpdatingTape() throws {
        let store = TapeStore(intakeDirectory: root)
        var tape = Tape.empty
        let cp = Checkpoint(id: 1, stage: .draft, round: 0, major: true, createdAt: Date())
        try store.writeCheckpoint(cp, files: ["draft.md": Data("hello".utf8)], into: &tape)

        XCTAssertEqual(tape.checkpoints, [cp])
        XCTAssertEqual(store.loadTape().checkpoints, [cp])
        let fileURL = store.checkpointDirectory(1).appendingPathComponent("draft.md")
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("hello".utf8))
    }

    /// A draft round's files are keyed `drafts/<i>.md` — a relative path whose own parent
    /// doesn't exist yet inside the fresh checkpoint directory.
    func testWriteCheckpointCreatesSubdirectoriesForNestedFiles() throws {
        let store = TapeStore(intakeDirectory: root)
        var tape = Tape.empty
        let cp = Checkpoint(id: 1, stage: .draft, round: 0, major: true, createdAt: Date())
        try store.writeCheckpoint(cp, files: ["drafts/0.md": Data("zero".utf8), "drafts/2.md": Data("two".utf8)], into: &tape)
        let drafts = store.checkpointDirectory(1).appendingPathComponent("drafts")
        XCTAssertEqual(try Data(contentsOf: drafts.appendingPathComponent("0.md")), Data("zero".utf8))
        XCTAssertEqual(try Data(contentsOf: drafts.appendingPathComponent("2.md")), Data("two".utf8))
        XCTAssertEqual(tape.checkpoints, [cp])
    }

    func testWriteCheckpointRemovesAnOrphanDirectoryFirst() throws {
        let store = TapeStore(intakeDirectory: root)
        // Simulate a prior crash: checkpoints/7/ exists with a stale file, but tape.json
        // never got the checkpoint appended (the crash happened between the two writes).
        let orphanDir = store.checkpointDirectory(7)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data("stale from the dead attempt".utf8).write(to: orphanDir.appendingPathComponent("stale.txt"))
        try Data("also stale".utf8).write(to: orphanDir.appendingPathComponent("draft.md"))

        var tape = Tape.empty
        let cp = Checkpoint(id: 7, stage: .draft, round: 0, major: true, createdAt: Date())
        try store.writeCheckpoint(cp, files: ["draft.md": Data("fresh content".utf8)], into: &tape)

        let dir = store.checkpointDirectory(7)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("stale.txt").path))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("draft.md")), Data("fresh content".utf8))
        XCTAssertEqual(tape.checkpoints, [cp])
    }

    func testOrphanCheckpointDirectoryWithNoTapeEntryIsIgnoredByLoad() throws {
        let store = TapeStore(intakeDirectory: root)
        var tape = Tape.empty
        try store.saveTape(tape)
        // An orphan directory with no corresponding tape entry (as a crash between writing
        // checkpoint files and saving the tape would leave behind).
        let orphanDir = store.checkpointDirectory(7)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanDir.appendingPathComponent("draft.md"))

        // loadTape only reads tape.json — the orphan directory is invisible to it.
        XCTAssertEqual(store.loadTape(), tape)
        XCTAssertTrue(store.loadTape().checkpoints.isEmpty)
    }

    // MARK: - runs/<run>/result.json

    func testSeatResultReadsWhatTheSeatWrote() throws {
        let store = TapeStore(intakeDirectory: root)
        XCTAssertNil(store.seatResult(run: "refine-1-reviewer"), "absent until the seat finishes")
        let dir = store.runDirectory("refine-1-reviewer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(###"{"kind":"reviewer","changeCount":14,"sections":["## 2. Scope"]}"###.utf8)
            .write(to: dir.appendingPathComponent("result.json"))
        XCTAssertEqual(store.seatResult(run: "refine-1-reviewer"),
                       SeatResult(kind: .reviewer, changeCount: 14, sections: ["## 2. Scope"]),
                       "every field but kind is optional on disk")
        try Data("{torn".utf8).write(to: dir.appendingPathComponent("result.json"))
        XCTAssertNil(store.seatResult(run: "refine-1-reviewer"))
    }

    /// A-6: a hand edit that takes a thread's change back drops that thread's source; one that
    /// leaves it in place, or touches something else, keeps it.
    func testAHandEditThatRevertsAThreadsChangeDropsItsSource() throws {
        let store = TapeStore(intakeDirectory: root)
        var tape = Tape()
        try store.writeCheckpoint(Checkpoint(id: 1, stage: .refine, round: 1, major: false, createdAt: Date()),
                                  files: ["plan.md": Data("We ship on Friday.\n".utf8)], into: &tape)
        let thread = ThreadID()
        let d = ThreadDiff(thread: thread, checkpoint: 1, anchor: NoteAnchor(checkpoint: 1, quote: "We ship on Friday."),
                           old: "We ship on Friday.", new: "We ship on Monday.")
        let source = ThreadEditSource(thread: thread, diff: d.id)
        try store.writeUserEdits(checkpoint: 1, markdown: "We ship on Monday.\nMore.\n")
        try store.recordThreadEdit(checkpoint: 1, source)

        try store.pruneThreadEdits(checkpoint: 1, markdown: "We ship on Monday.\nMore, edited.\n") { _ in d }
        XCTAssertEqual(store.threadEditSources(checkpoint: 1), [source], "the change is still there")
        try store.writeUserEdits(checkpoint: 1, markdown: "We ship on Friday.\nMore.\n")
        try store.pruneThreadEdits(checkpoint: 1, markdown: "We ship on Friday.\nMore.\n") { _ in d }
        XCTAssertEqual(store.threadEditSources(checkpoint: 1), [], "taken back: no source")
    }
}
