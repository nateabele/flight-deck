import XCTest
import CryptoKit
@testable import IntakeKit

/// A canvas behind `flightdeck canvas …`, as the app answers it: one intake canvas, its head, its checkpoints, and the
/// files `export-checkpoint` and `snapshot` write. Every call is logged by its verb.
final class FakeCanvasCLI: CanvasCLI, @unchecked Sendable {
    struct Checkpoint { var rev: Int; var branch: String; var label: String }
    private let lock = NSLock()
    private var _log: [[String]] = []
    private var nextRev = 1
    private(set) var head = (rev: 1, branch: "main")
    private var checkpoints: [String: Checkpoint] = [:]
    var createExit: Int32 = 0
    var createStderr = ""
    var initialState = "ready"
    /// A verb that never answers (the app hung on a socket reply).
    var hang: String?
    var streamed: [String] = []
    /// `canvas --help` lists `export-checkpoint … [--player]`: the CLI of a build with the canvas player.
    var offersPlayer = false
    /// The app behind the CLI ignores `--player` (an app older than the CLI): it writes the static export only.
    var appIgnoresPlayer = false
    /// The player export also writes `index.html` (a copy of `player.html`) and names it the export's entry.
    var playerIndex = false
    /// The help's text, when a test needs another one than the default.
    var helpText: String?
    /// The CLI lists the flag but its parser refuses it (`unexpected flag --player`, exit 2).
    var rejectsPlayer = false
    /// The `player.entry` the export records.
    var playerEntryName = "player.html"
    /// The checkpoint each `restore.apply` brought the head back to.
    var restoredTo: [String] = []
    var log: [[String]] { lock.withLock { _log } }
    var verbs: [String] { log.map { $0[0] == "apply" ? "apply:" + (Self.kind($0[2]) ?? "?") : $0[0] } }
    /// A checkpoint retained at the current head, by the agent path unless a label says otherwise.
    func retain(_ checkpoint: String, label: String? = nil) {
        lock.withLock { checkpoints[checkpoint] = Checkpoint(rev: head.rev, branch: head.branch, label: label ?? CanvasCompMaker.producerLabel(checkpoint)) }
    }
    /// What an unsaved human text edit does: a new revision on another branch (a restore, then a `text` op).
    func moveHead() { lock.withLock { nextRev += 1; head = (nextRev, "edit-\(nextRev)") } }
    func checkpoint(_ id: String) -> Checkpoint? { lock.withLock { checkpoints[id] } }

    static func kind(_ json: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["kind"] as? String
    }
    private func ok(_ object: [String: Any]) -> CanvasCLIResult {
        CanvasCLIResult(exitCode: 0, stdout: try! JSONSerialization.data(withJSONObject: object), stderr: "")
    }
    func run(_ arguments: [String], stdin: URL?) async throws -> CanvasCLIResult {
        if arguments[0] == hang { try await Task.sleep(nanoseconds: 60_000_000_000) }
        lock.lock(); defer { lock.unlock() }
        _log.append(arguments)
        switch arguments[0] {
        case "create":
            guard createExit == 0 else { return CanvasCLIResult(exitCode: createExit, stdout: Data(), stderr: createStderr) }
            return ok(["canvasId": "c1", "documentId": "d1", "state": initialState])
        case "status": return ok(["state": "ready"])
        case "--help":
            let line = offersPlayer ? "  export-checkpoint ID CHECKPOINT --out DIR [--player]" : "  export-checkpoint ID CHECKPOINT --out DIR"
            return CanvasCLIResult(exitCode: 0, stdout: Data((helpText ?? "flightdeck canvas\n\(line)\n").utf8), stderr: "")
        case "stream":
            streamed.append(stdin.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "")
            nextRev += 1; head.rev = nextRev
            return CanvasCLIResult(exitCode: 0, stdout: Data(), stderr: "")
        case "apply":
            let command = try JSONSerialization.jsonObject(with: Data(arguments[2].utf8)) as! [String: Any]
            switch command["kind"] as? String {
            case "checkpoint.list":
                return ok(["revision": "rev\(head.rev)", "branchId": head.branch,
                           "checkpoints": checkpoints.map { ["id": $0.key, "branchId": $0.value.branch, "revision": "rev\($0.value.rev)", "label": $0.value.label] }])
            case "checkpoint.create":
                XCTAssertEqual(command["expectedRevision"] as? String, "rev\(head.rev)")
                XCTAssertEqual(command["expectedBranchId"] as? String, head.branch)
                checkpoints[command["checkpointId"] as! String] = Checkpoint(rev: head.rev, branch: head.branch, label: command["label"] as? String ?? "")
                return ok(["revision": "rev\(head.rev)"])
            case "scope.inspect": return ok(["scopeHash": String(repeating: "a", count: 64), "revision": "rev\(head.rev)"])
            case "restore.preview": return ok(["plan": ["planHash": String(repeating: "b", count: 64)]])
            case "restore.apply":
                let request = command["request"] as! [String: Any]
                XCTAssertEqual(request["expectedRevision"] as? String, "rev\(head.rev)")
                XCTAssertEqual(request["statePolicy"] as? String, "preserve-compatible")
                let target = request["checkpointId"] as! String
                restoredTo.append(target)
                nextRev += 1; head = (nextRev, "restored-\(nextRev)")
                return ok(["revision": "rev\(head.rev)", "branchId": head.branch])
            default: return ok([:])
            }
        case "export-checkpoint":
            let out = URL(fileURLWithPath: arguments[4])
            try FileManager.default.createDirectory(at: out.appendingPathComponent("assets"), withIntermediateDirectories: true)
            let manifest: [String: Any] = ["format": "flightdeck-checkpoint-export", "checkpointId": arguments[2], "entry": "home@phone.html",
                                           "defaultScreen": "home", "defaultViewport": "phone",
                                           "screens": [["id": "settings", "label": "Settings"], ["id": "home", "label": "Home"]],
                                           "viewports": [["id": "desktop"], ["id": "phone"]]]
            var written = manifest
            if arguments.dropFirst(5).contains("--player") {
                guard offersPlayer, !rejectsPlayer else { return CanvasCLIResult(exitCode: 2, stdout: Data(), stderr: "flightdeck: canvas export-checkpoint: unexpected flag --player") }
                if !appIgnoresPlayer {
                    written["player"] = ["entry": playerEntryName, "script": "player.js", "document": "document.json", "format": "fd-canvas-player-1"]
                    for name in ["player.html", "player.js", "document.json"] { try Data(name.utf8).write(to: out.appendingPathComponent(name)) }
                    if playerIndex {
                        // As the real export at canvas-engine 1.3.1 does: `index.html` beside `player.html`, named in
                        // `player.index`; `checkpoint.json`'s own `entry` stays the static default page.
                        try Data("player.html".utf8).write(to: out.appendingPathComponent("index.html"))
                        written["player"] = ["entry": playerEntryName, "index": "index.html", "script": "player.js", "document": "document.json", "format": "fd-canvas-player-1"]
                    }
                }
            }
            try JSONSerialization.data(withJSONObject: written).write(to: out.appendingPathComponent("checkpoint.json"))
            for page in ["home@phone", "home@desktop", "settings@phone", "settings@desktop"] {
                try Data("<p>\(page)</p>".utf8).write(to: out.appendingPathComponent(page + ".html"))
            }
            try Data("kit".utf8).write(to: out.appendingPathComponent("assets/kit.css"))
            return ok(["entry": "home@phone.html"])
        case "snapshot":
            let out = URL(fileURLWithPath: arguments[4])
            for name in ["home-phone", "settings-phone", "home-desktop"] { try Data("png:\(name)".utf8).write(to: out.appendingPathComponent("snapshot@\(name).png")) }
            return ok(["files": []])
        default: return CanvasCLIResult(exitCode: 2, stdout: Data(), stderr: "unknown")
        }
    }
}

final class CanvasCompMakerTests: XCTestCase {
    private var draft: URL!
    private let intake = UUID()
    override func setUpWithError() throws {
        draft = FileManager.default.temporaryDirectory.appendingPathComponent("comp-draft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        try Data(#"{"id":"r1-a","ops":[{"op":"add","to":"root","id":"home","type":"VStack"}]}"#.utf8 + [0x0A])
            .write(to: draft.appendingPathComponent(CanvasCompFiles.source))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: draft) }
    private func maker(_ cli: FakeCanvasCLI) -> CanvasCompMaker { CanvasCompMaker(cli: cli, readyAttempts: 3, readyInterval: .milliseconds(1)) }

    func testAComp_IsCreatedStreamedCheckpointedExportedAndSnapshottedIntoTheDraft() async throws {
        let cli = FakeCanvasCLI()
        let result = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        XCTAssertEqual(cli.verbs, ["create", "apply:checkpoint.list", "stream", "apply:checkpoint.list", "apply:checkpoint.create",
                                   "apply:checkpoint.list", "--help", "export-checkpoint", "snapshot"])
        XCTAssertEqual(cli.log[0], ["create", "--intake", intake.uuidString, "--visual", "settings-flow"])
        XCTAssertTrue(cli.streamed.first?.contains("r1-a") == true, "the agent's NDJSON was streamed as it is")
        XCTAssertEqual(cli.log[7], ["export-checkpoint", "c1", "settings-flow-r1", "--out", draft.appendingPathComponent("export").path],
                       "a CLI without the player gets no --player")
        XCTAssertEqual(cli.log[8], ["snapshot", "c1", "settings-flow-r1", "--out", draft.path])
        // The defaults first: `VisualManifest` reads the first state and size as the default.
        XCTAssertEqual(result, CanvasCompResult(states: ["home", "settings"], sizes: ["phone", "desktop"], entry: "export/home@phone.html"))
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertEqual(ref, CanvasCompRef(canvasID: "c1", documentID: "d1", branchID: "main", checkpointID: "settings-flow-r1",
                                          screens: ["home", "settings"], viewports: ["phone", "desktop"], createdBy: "thread",
                                          intakeID: intake, visualID: "settings-flow", revision: 1))
        XCTAssertTrue(ref.isConsistent)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json"))) as! [String: Any]
        XCTAssertEqual(Set(raw.keys), ["canvasID", "documentID", "branchID", "checkpointID", "screens", "viewports", "createdBy", "intakeID", "visualID", "revision"],
                       "the CanvasArtifact shape of spec §8")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.appendingPathComponent("snapshot@home-phone.png").path))
    }

    /// Wave 2 stream E: a CLI that offers the canvas player exports with `--player`, and the reference names the player's
    /// entry, so the phone opens the comp interactive.
    func testACLIWithThePlayerExportsItAndTheRefNamesItsEntry() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true
        let result = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        let export = try XCTUnwrap(cli.log.first { $0[0] == "export-checkpoint" })
        XCTAssertEqual(export, ["export-checkpoint", "c1", "settings-flow-r1", "--out", draft.appendingPathComponent("export").path, "--player"])
        XCTAssertEqual(result.entry, "export/home@phone.html", "the manifest's entry stays the static page release and the Mac read")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertEqual(ref.player, "export/player.html")
        XCTAssertTrue(ref.isConsistent)
        for name in ["player.html", "player.js", "document.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: draft.appendingPathComponent("export/\(name)").path), name)
        }
    }

    /// The canvas session's later `--player` export also writes `index.html` and names it `player.index`. The manifest's
    /// entry is that page, the one the phone opens; the reference still names the player entry `checkpoint.json` records.
    func testAPlayerExportWhoseEntryIsIndexHtmlIsRecordedAsTheExportSays() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.playerIndex = true
        let result = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        XCTAssertEqual(result.entry, "export/index.html")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertEqual(ref.player, "export/player.html")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.appendingPathComponent("export/index.html").path))
    }

    /// A CLI that takes `--player` in front of an app that writes no player (its `checkpoint.json` names none) records none,
    /// and the comp is the static export it always was.
    func testAnExportThatWroteNoPlayerRecordsNone() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.appIgnoresPlayer = true
        _ = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        XCTAssertEqual(cli.log.first { $0[0] == "export-checkpoint" }?.last, "--player")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertNil(ref.player)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json"))) as! [String: Any]
        XCTAssertNil(raw["player"], "no key at all: canvas.ref.json is the shape it was")
    }

    /// Review E-4: `--player` counts only as an option of `export-checkpoint`'s usage line. The flag named for another verb,
    /// or in prose, is not an offer.
    func testThePlayerFlagCountsOnlyOnTheExportCheckpointUsageLine() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true
        cli.helpText = """
            flightdeck canvas
              export-checkpoint ID CHECKPOINT --out DIR
                                          static pages; the --player option is not here yet
              snapshot ID CHECKPOINT --out DIR [--player]
            Use --player once export-checkpoint takes it.
            """
        _ = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        XCTAssertEqual(cli.log.first { $0[0] == "export-checkpoint" }?.contains("--player"), false)
        cli.helpText = "flightdeck canvas\n  export-checkpoint ID CHECKPOINT --out DIR [--player]\n"
        try FileManager.default.removeItem(at: draft.appendingPathComponent("export"))
        _ = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        XCTAssertEqual(cli.log.last { $0[0] == "export-checkpoint" }?.last, "--player", "the usage line's option is an offer")
    }

    /// Review E-4: a CLI whose help offers `--player` but whose parser refuses it still makes the comp: the export runs once
    /// more without the flag, and the comp is static.
    func testAnExportRefusingThePlayerFlagIsRetriedOnceWithoutIt() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.rejectsPlayer = true
        let result = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        let exports = cli.log.filter { $0[0] == "export-checkpoint" }
        XCTAssertEqual(exports.map { $0.contains("--player") }, [true, false])
        XCTAssertEqual(result.entry, "export/home@phone.html")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertNil(ref.player)
    }

    /// Review E-6: a recorded player entry that is not an `.html` page of the export is not recorded.
    func testAPlayerEntryThatIsNotAnHTMLPageIsNotRecorded() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.playerEntryName = "player.js"
        _ = try await maker(cli).makeComp(intake: intake, visualID: "settings-flow", revision: 1, draft: draft)
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertNil(ref.player)
    }

    /// An older `canvas.ref.json`, written before the player, still reads.
    func testARefWrittenBeforeThePlayerStillDecodes() throws {
        let old = #"{"canvasID":"c1","documentID":"d1","branchID":"main","checkpointID":"a-r1","screens":["home"],"viewports":["phone"],"#
            + #""createdBy":"thread","intakeID":"\#(intake.uuidString)","visualID":"a","revision":1}"#
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(old.utf8))
        XCTAssertNil(ref.player)
        XCTAssertTrue(ref.isConsistent)
    }

    func testARetryAfterTheCheckpointLandedStreamsNothingAgain() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r2")
        _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: draft)
        XCTAssertFalse(cli.verbs.contains("stream"))
        XCTAssertFalse(cli.verbs.contains("apply:checkpoint.create"))
    }

    func testTheAppClosedIsAppNotRunningAndCanvasOffIsCanvasDisabled() async throws {
        let closed = FakeCanvasCLI(); closed.createExit = 69
        do { _ = try await maker(closed).makeComp(intake: intake, visualID: "pairing", revision: 1, draft: draft); XCTFail("made a comp with the app closed") }
        catch { XCTAssertEqual(error as? CanvasCompError, .appNotRunning) }
        XCTAssertEqual(CanvasCompMaker.appAbsent, "open Flight Deck to make comps")

        let off = FakeCanvasCLI(); off.createExit = 1; off.createStderr = "flightdeck: canvas_disabled: Enable Canvas in Settings → Devices.\n"
        do { _ = try await maker(off).makeComp(intake: intake, visualID: "pairing", revision: 1, draft: draft); XCTFail("made a comp with Canvas off") }
        catch { XCTAssertEqual(error as? CanvasCompError, .canvasDisabled) }

        let disabledEngine = FakeCanvasCLI(); disabledEngine.initialState = "disabled"
        do { _ = try await maker(disabledEngine).makeComp(intake: intake, visualID: "pairing", revision: 1, draft: draft); XCTFail() }
        catch { XCTAssertEqual(error as? CanvasCompError, .canvasDisabled) }
    }

    /// D-I1: an unsaved human edit (or an older revision opened in edit mode) moved the head off r1. The agent's r2 is a delta
    /// against r1, so the head goes back to r1 first and the delta is streamed and checkpointed there.
    func testAnAgentRevisionIsStreamedOntoItsParentCheckpointNotAMovedHead() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1")
        cli.moveHead()
        _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: draft)
        XCTAssertEqual(cli.restoredTo, ["pairing-r1"])
        let verbs = cli.verbs
        let restore = try XCTUnwrap(verbs.firstIndex(of: "apply:restore.apply")), stream = try XCTUnwrap(verbs.firstIndex(of: "stream"))
        XCTAssertLessThan(restore, stream, "the head is back on r1 before the delta is streamed")
        XCTAssertTrue(cli.checkpoint("pairing-r2")?.branch.hasPrefix("restored-") == true, "r2 is taken on the restored r1, not the edit's branch")
        // A head already on r1 is not restored again.
        let still = FakeCanvasCLI(); still.retain("pairing-r1")
        _ = try await maker(still).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: draft.appendingPathComponent("b"))
        XCTAssertTrue(still.restoredTo.isEmpty)
    }

    /// D-I2: a retained checkpoint counts as this path's own retry only when this path made it.
    func testACheckpointAnotherWriterTookIsRefusedAndAHumanEditNeverCreatesOne() async throws {
        let human = FakeCanvasCLI(); human.retain("pairing-r2", label: "pairing-r2")
        do { _ = try await maker(human).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: draft); XCTFail("took the human's r2") }
        catch { XCTAssertEqual(error as? CanvasCompError, .failed("pairing-r2 is already taken by another edit")) }
        XCTAssertFalse(human.verbs.contains("stream"))

        let edit = draft.appendingPathComponent("edit", isDirectory: true)
        try FileManager.default.createDirectory(at: edit, withIntermediateDirectories: true)
        try Data(#"{"createdBy":"you"}"#.utf8).write(to: edit.appendingPathComponent("visual.json"))
        let agent = FakeCanvasCLI(); agent.retain("pairing-r2")
        do { _ = try await maker(agent).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit); XCTFail("labelled the agent's r2 as yours") }
        catch { XCTAssertEqual(error as? CanvasCompError, .failed("pairing-r2 is already taken by another edit")) }
        let missing = FakeCanvasCLI()
        do { _ = try await maker(missing).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit); XCTFail("invented a saved edit") }
        catch { XCTAssertEqual(error as? CanvasCompError, .failed("pairing-r2 is not a saved edit")) }
        XCTAssertFalse(missing.verbs.contains("apply:checkpoint.create"), "the human path never makes a checkpoint")
        let saved = FakeCanvasCLI(); saved.retain("pairing-r2", label: "pairing-r2")
        let result = try await maker(saved).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit)
        XCTAssertEqual(result.entry, "export/home@phone.html")
        XCTAssertFalse(saved.verbs.contains("stream")); XCTAssertFalse(saved.verbs.contains("apply:checkpoint.create"))
    }

    /// D-M6: an app that never answers fails the job instead of holding the runner.
    func testACanvasThatNeverAnswersFailsTheJob() async throws {
        let cli = FakeCanvasCLI(); cli.hang = "export-checkpoint"
        let started = Date()
        do { _ = try await CanvasCompMaker(cli: cli, readyAttempts: 1, readyInterval: .milliseconds(1), deadline: .milliseconds(200))
                .makeComp(intake: intake, visualID: "pairing", revision: 1, draft: draft); XCTFail() }
        catch { XCTAssertEqual(error as? CanvasCompError, .failed("the canvas did not answer export-checkpoint in time")) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testTheLiveCLIRedirectsStdinThroughAShellWithEveryValueAsAnArgument() async throws {
        final class Recorder: CommandRunner, @unchecked Sendable {
            var calls: [(String, [String])] = []
            func run(executable: String, arguments: [String], cwd: URL, environment: [String: String], processGroup: Bool,
                     onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
                calls.append((executable, arguments)); return CommandResult(stdout: Data(), stderr: "", exitCode: 0)
            }
        }
        let recorder = Recorder()
        let cli = FlightdeckCanvasCLI(executable: URL(fileURLWithPath: "/Apps/Flight Deck.app/Contents/MacOS/flightdeck"), environment: [:], runner: recorder)
        _ = try await cli.run(["stream", "c1"], stdin: URL(fileURLWithPath: "/tmp/a b/comp.ndjson"))
        _ = try await cli.run(["status", "c1"], stdin: nil)
        XCTAssertEqual(recorder.calls[0].0, "/bin/sh")
        XCTAssertEqual(Array(recorder.calls[0].1.dropFirst(2)), ["/Apps/Flight Deck.app/Contents/MacOS/flightdeck", "/tmp/a b/comp.ndjson", "canvas", "stream", "c1"])
        XCTAssertEqual(recorder.calls[1].0, "/Apps/Flight Deck.app/Contents/MacOS/flightdeck")
        XCTAssertEqual(recorder.calls[1].1, ["canvas", "status", "c1"])
    }
}

/// The inbox's half in the log, the two P2b thread commands, and ThreadRunner making a saved edit its revision.
final class CanvasCompThreadTests: XCTestCase {
    private var root: URL!
    private var intakeID: UUID!
    private var directory: URL { IntakeStore(root: root).directory(for: intakeID) }
    private var tapes: TapeStore { TapeStore(intakeDirectory: directory) }
    private var commands: ThreadCommandStore { ThreadCommandStore(intakeDirectory: directory) }
    private let vid = VisualID(rawValue: "pairing")!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-comps-\(UUID().uuidString)")
        let project = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let intake = Intake(projectPath: project.path, intent: "Add a settings screen")
        intakeID = intake.id
        try IntakeStore(root: root).save(intake)
        var tape = Tape()
        try tapes.writeCheckpoint(Checkpoint(id: 1, stage: .refine, round: 1, major: false, createdAt: Date()),
                                  files: ["plan.md": Data("# Plan\n".utf8)], into: &tape)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testTheNewCommandsRoundTripAndNameTheirThread() throws {
        let thread = ThreadID()
        let pins = [VisualPin(revision: 1, target: .init(element: "home-go"), note: "Bigger", id: "t1", status: "open")]
        for command in [ThreadCommand.pins(thread, visualID: "pairing", revision: 1, pins: pins), .compEdited(thread, visualID: "pairing", revision: 2)] {
            let data = try JSONEncoder().encode(command)
            XCTAssertEqual(try JSONDecoder().decode(ThreadCommand.self, from: data), command)
            XCTAssertEqual(command.thread, thread)
        }
    }

    func testAppendUnlessPresentWritesOneLinePerMessageIDHoweverOftenItIsDelivered() throws {
        let thread = ThreadID()
        let message = ThreadCommand.message(thread, text: "Comments", messageID: "m-1", source: "canvas", elementID: "home-go", subjectRevision: "rev3")
        func present(_ c: ThreadCommand, _ log: [ThreadCommand]) -> Bool {
            guard case .message(_, _, let id, _, _, _) = c else { return false }
            return log.contains { if case .message(_, _, id, _, _, _) = $0 { true } else { false } }
        }
        XCTAssertEqual(try commands.append([message], unlessPresent: present).count, 1)
        XCTAssertEqual(try commands.append([message], unlessPresent: present).count, 0)
        XCTAssertEqual(try commands.append([message, message], unlessPresent: present).count, 0)
        XCTAssertEqual(commands.commands(after: 0).count, 1)
    }

    /// r1 on disk as a comp the canvas made: its export, snapshots, ref and manifest; the block names it primary.
    private func writeR1() throws {
        let folder = tapes.revisionDirectory(vid, r: 1)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("export"), withIntermediateDirectories: true)
        try Data("<p>r1</p>".utf8).write(to: folder.appendingPathComponent("export/home@phone.html"))
        try Data("png".utf8).write(to: folder.appendingPathComponent("snapshot@home-phone.png"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("canvas.ref.json"))
        let files = try CanvasCompRevision.files(in: folder)
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.screen", title: "Pairing",
                                      entry: "export/home@phone.html", states: ["home"], sizes: ["phone"], pins: .element,
                                      madeOnCheckpoint: 1, madeBy: .round("refine-1"), primary: true, files: files)
        try CanvasCompRevision.write(manifest, to: folder.appendingPathComponent("manifest.json"))
        let ref = RevisionRef(visualID: vid, r: 1)
        try CanvasCompRevision.write(BlockState(representations: [ref], primary: ref), to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
    }

    /// What the app's canvas would make of checkpoint `pairing-r2`: the export and snapshots, written into the draft.
    final class Drafts: @unchecked Sendable { var seen: [URL] = [] }
    struct StubMaker: CanvasCompMaking {
        var fail: CanvasCompError?
        var drafts = Drafts()
        /// Thrown after the draft has files in it.
        var other: (any Error)?
        /// Waits until cancelled, then throws `CancellationError` (a SIGTERM while the canvas boots).
        var waitForCancel = false
        func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
            drafts.seen.append(draft)
            if waitForCancel { while true { try await Task.sleep(nanoseconds: 5_000_000) } }
            if let fail { throw fail }
            if let other { try Data("x".utf8).write(to: draft.appendingPathComponent("partial")); throw other }
            try FileManager.default.createDirectory(at: draft.appendingPathComponent("export"), withIntermediateDirectories: true)
            try Data("<p>edited</p>".utf8).write(to: draft.appendingPathComponent("export/home@phone.html"))
            try Data("png2".utf8).write(to: draft.appendingPathComponent("snapshot@home-phone.png"))
            let by = (try? JSONSerialization.jsonObject(with: Data(contentsOf: draft.appendingPathComponent("visual.json"))) as? [String: Any])?["createdBy"] as? String
            try JSONEncoder().encode(CanvasCompRef(canvasID: "c1", documentID: "d1", branchID: "main", checkpointID: "\(visualID)-r\(revision)",
                                                   screens: ["home"], viewports: ["phone"], createdBy: by ?? "?", intakeID: intake, visualID: visualID,
                                                   revision: revision)).write(to: draft.appendingPathComponent("canvas.ref.json"))
            return CanvasCompResult(states: ["home"], sizes: ["phone"], entry: "export/home@phone.html")
        }
    }

    private func run(_ maker: (any CanvasCompMaking)?) async {
        await ThreadRunner(root: root, intakeID: intakeID, executor: NoAgent(), pollInterval: .milliseconds(10), compMaker: maker).run()
    }
    struct NoAgent: ThreadTurnExecuting {
        func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome { .answered(ThreadAnswer(reply: "", decision: "", actions: []), sessionID: "s") }
    }

    func testASavedEditBecomesTheNextRevisionAsAHumanEditInThePlaceOfItsParent() async throws {
        try writeR1()
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 2))
        await run(StubMaker())
        let store = DiskVisualStore(intakeDirectory: directory)
        let r2 = try XCTUnwrap(store.revision(vid, r: 2), "no r2")
        XCTAssertEqual(r2.manifest.madeBy, .you)
        XCTAssertEqual(r2.manifest.parent, 1)
        XCTAssertEqual(r2.manifest.kind, "comp.screen")
        XCTAssertTrue(r2.manifest.primary)
        XCTAssertEqual(Set(r2.manifest.files.map(\.path)), ["canvas.ref.json", "export/home@phone.html", "snapshot@home-phone.png", "visual.json"])
        XCTAssertEqual(store.read(vid, r: 2, name: "export/home@phone.html", offset: 0, limit: 100)?.data, Data("<p>edited</p>".utf8))
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: XCTUnwrap(store.read(vid, r: 2, name: "canvas.ref.json", offset: 0, limit: 10_000)).data)
        XCTAssertEqual(ref.createdBy, "you")
        XCTAssertEqual(ref.checkpointID, "pairing-r2")
        XCTAssertEqual(store.blockState(vid), BlockState(representations: [RevisionRef(visualID: vid, r: 2)], primary: RevisionRef(visualID: vid, r: 2)))
        XCTAssertNotNil(store.revision(vid, r: 1), "the parent stays")
        XCTAssertTrue(ThreadStore(intakeDirectory: directory).pendingCompEdits().isEmpty)
    }

    /// D-M1: the app writes a human edit's export into a staging folder ThreadRunner names outside `visuals/`; only
    /// ThreadRunner moves it into `visuals/<id>/r<n>`.
    func testAHumanEditIsStagedOutsideVisualsAndMovedInByThreadRunner() async throws {
        try writeR1()
        let maker = StubMaker()
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 2))
        await run(maker)
        let draft = try XCTUnwrap(maker.drafts.seen.first).standardizedFileURL.path
        XCTAssertFalse(draft.hasPrefix(tapes.visualsRoot.standardizedFileURL.path), draft)
        XCTAssertTrue(draft.hasPrefix(ThreadStore(intakeDirectory: directory).compEditsDirectory.standardizedFileURL.path), draft)
        XCTAssertNotNil(DiskVisualStore(intakeDirectory: directory).revision(vid, r: 2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft))
    }

    /// D-I2: an r<n> already on disk that is not this saved edit is not taken for it.
    func testASavedEditWhoseRevisionNumberAnAgentTookFailsInsteadOfPassingSilently() async throws {
        try writeR1()
        try await CanvasCompRevision.finalizeHumanEdit(intakeDirectory: directory, intake: intakeID, visualID: "pairing", revision: 2,
                                                       maker: StubMaker(), madeOnCheckpoint: 1)
        // r2 is the human's now; the same edit again is a no-op, not an error.
        try await CanvasCompRevision.finalizeHumanEdit(intakeDirectory: directory, intake: intakeID, visualID: "pairing", revision: 2,
                                                       maker: StubMaker(), madeOnCheckpoint: 1)
        // An agent's r3 on disk: a saved edit named r3 is refused.
        let r3 = tapes.revisionDirectory(vid, r: 3)
        try FileManager.default.createDirectory(at: r3, withIntermediateDirectories: true)
        try JSONEncoder().encode(CanvasCompRef(canvasID: "c1", documentID: "d1", branchID: "main", checkpointID: "pairing-r3", screens: ["home"], viewports: ["phone"],
                                               createdBy: "thread", intakeID: intakeID, visualID: "pairing", revision: 3)).write(to: r3.appendingPathComponent("canvas.ref.json"))
        let files = try CanvasCompRevision.files(in: r3)
        try CanvasCompRevision.write(VisualManifest(provider: "fd.comp.canvas", providerVersion: "1", kind: "comp.screen", title: "", entry: "x",
                                                    madeOnCheckpoint: 1, madeBy: .thread(ThreadID()), files: files), to: r3.appendingPathComponent("manifest.json"))
        do { try await CanvasCompRevision.finalizeHumanEdit(intakeDirectory: directory, intake: intakeID, visualID: "pairing", revision: 3,
                                                            maker: StubMaker(), madeOnCheckpoint: 1); XCTFail("an agent's r3 passed as the edit") }
        catch { XCTAssertEqual("\(error)", "r3 of pairing is already taken by another edit") }
    }

    /// D-M3: a runner told to stop keeps the job for the next runner; any failure removes the staging folder.
    func testAStoppedRunnerKeepsTheEditQueuedAndEveryFailureRemovesItsDraft() async throws {
        try writeR1()
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 2))
        let maker = StubMaker(waitForCancel: true)
        let task = Task { await run(maker) }
        let deadline = Date().addingTimeInterval(10)
        while maker.drafts.seen.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        task.cancel(); await task.value
        let threads = ThreadStore(intakeDirectory: directory)
        XCTAssertEqual(threads.pendingCompEdits(), [CanvasCompEditJob(visualID: "pairing", revision: 2)], "the job waits for the next runner")
        XCTAssertNil(threads.compEditFailure(visualID: "pairing", revision: 2))

        struct Disk: Error {}
        let broken = StubMaker(other: Disk())
        do { try await CanvasCompRevision.finalizeHumanEdit(intakeDirectory: directory, intake: intakeID, visualID: "pairing", revision: 2,
                                                            maker: broken, madeOnCheckpoint: 1); XCTFail() } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(broken.drafts.seen.first).path), "a non-canvas error leaves no draft")
    }

    func testAnEditThatCannotBeMadeEndsWithItsReasonAndTheRunnerExits() async throws {
        try writeR1()
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 2))
        await run(StubMaker(fail: .appNotRunning))
        let threads = ThreadStore(intakeDirectory: directory)
        XCTAssertNil(DiskVisualStore(intakeDirectory: directory).revision(vid, r: 2))
        XCTAssertEqual(threads.compEditFailure(visualID: "pairing", revision: 2), "open Flight Deck to make comps")
        XCTAssertTrue(threads.pendingCompEdits().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore(intakeDirectory: directory).compEditsDirectory.appendingPathComponent("pairing-r2.draft").path))

        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 3))
        await run(nil)
        XCTAssertEqual(threads.compEditFailure(visualID: "pairing", revision: 3), "comps aren't available yet")
    }

    func testPinsAreMirroredIntoTheRevisionAndReadBackAndOnlyThatRevisionsPins() async throws {
        try writeR1()
        let pins = [VisualPin(revision: 1, target: .init(element: "home-go"), note: "Bigger", id: "t1", status: "open"),
                    VisualPin(revision: 7, target: .init(element: "x"), note: "elsewhere")]
        try commands.append(.pins(ThreadID(), visualID: "pairing", revision: 1, pins: pins))
        await run(nil)
        let store = DiskVisualStore(intakeDirectory: directory)
        XCTAssertEqual(store.pins(vid, r: 1)?.pins, [pins[0]])
        XCTAssertFalse(store.revision(vid, r: 1)!.manifest.files.contains { $0.path == "pins.json" }, "pins are not a manifest file")
        XCTAssertNil(store.read(vid, r: 1, name: "pins.json", offset: 0, limit: 100), "the web view is never served pins")
    }

    func testAnnotationListBecomesPinsOfTheRevisionItWasMadeOn() throws {
        let reply = #"{"annotations":[{"threadId":"t1","nodeId":"home-go","subjectRevision":"rev3","text":"Bigger","status":"open","replies":[{"id":"a","actorId":"x","text":"ok"}]},{"threadId":"t2","nodeId":"home","subjectRevision":"rev9","text":"Other","status":"open","replies":[]}],"lastSeq":4}"#
        let pins = try XCTUnwrap(VisualPins.fromAnnotationList(Data(reply.utf8), revision: 2, subjectRevision: "rev3"))
        XCTAssertEqual(pins.pins, [VisualPin(revision: 2, target: .init(element: "home-go"), note: "Bigger", id: "t1", status: "open", replies: ["ok"])])
    }
}

/// Release of a plan with a comp, into a real git repo: the stored export, snapshots and pins are what is committed,
/// byte for byte, and nothing asks a canvas (the store is all the exporter has).
final class CanvasCompReleaseTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("comp-release-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func git(_ repo: URL, _ args: String...) async throws -> String {
        let r = try await SystemCommandRunner().run(executable: "git", arguments: ["-C", repo.path] + args, cwd: repo, environment: ProcessInfo.processInfo.environment)
        XCTAssertEqual(r.exitCode, 0, "git \(args): \(r.stderr)")
        return String(decoding: r.stdout, as: UTF8.self)
    }

    /// D-M2: a comp revision is final only with its export and snapshots (§18); release refuses one without them and
    /// never re-exports.
    func testReleaseRefusesACompRevisionWithoutItsStoredExportOrSnapshots() throws {
        let intake = root.appendingPathComponent("intake", isDirectory: true), tapes = TapeStore(intakeDirectory: intake)
        let vid = VisualID(rawValue: "settings")!, folder = tapes.revisionDirectory(vid, r: 1)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("canvas.ref.json"))
        try CanvasCompRevision.write(VisualManifest(provider: "fd.comp.canvas", providerVersion: "1", kind: "comp.screen", title: "S", entry: "export/home@phone.html",
                                                    states: ["home"], sizes: ["phone"], madeOnCheckpoint: 1, madeBy: .you, primary: true,
                                                    files: try CanvasCompRevision.files(in: folder)), to: folder.appendingPathComponent("manifest.json"))
        let ref = RevisionRef(visualID: vid, r: 1)
        try CanvasCompRevision.write(BlockState(representations: [ref], primary: ref), to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
        XCTAssertThrowsError(try PlanExporter.export(plan: "```fd-visual id=settings\nS\n```\n", slug: "s", intakeID: "i",
                                                     store: DiskVisualStore(intakeDirectory: intake), blockStates: [:])) {
            XCTAssertEqual($0 as? PlanExporter.Failure, .incompleteComp(visual: "settings"))
        }
    }

    func testReleaseCopiesTheStoredExportSnapshotsAndPinsAndCommitsOnlyThePlanFolder() async throws {
        let intake = root.appendingPathComponent("intake", isDirectory: true), repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try await git(repo, "init", "-q"); _ = try await git(repo, "config", "user.email", "t@example.com")
        _ = try await git(repo, "config", "user.name", "T"); _ = try await git(repo, "config", "commit.gpgsign", "false")
        try "x\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await git(repo, "add", "-A"); _ = try await git(repo, "commit", "-q", "-m", "init")

        let vid = VisualID(rawValue: "settings")!, tapes = TapeStore(intakeDirectory: intake)
        let folder = tapes.revisionDirectory(vid, r: 1)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("export/assets"), withIntermediateDirectories: true)
        let page = Data("<!doctype html><p data-node-id=\"home-go\">Continue</p>".utf8)
        try page.write(to: folder.appendingPathComponent("export/home@phone.html"))
        try Data("kit".utf8).write(to: folder.appendingPathComponent("export/assets/kit.css"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("export/checkpoint.json"))
        try Data("PNG".utf8).write(to: folder.appendingPathComponent("snapshot@home-phone.png"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("canvas.ref.json"))
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.screen", title: "Settings",
                                      entry: "export/home@phone.html", states: ["home"], sizes: ["phone"], pins: .element,
                                      madeOnCheckpoint: 1, madeBy: .thread(ThreadID()), primary: true, files: try CanvasCompRevision.files(in: folder))
        try CanvasCompRevision.write(manifest, to: folder.appendingPathComponent("manifest.json"))
        let ref = RevisionRef(visualID: vid, r: 1)
        try CanvasCompRevision.write(BlockState(representations: [ref], primary: ref), to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
        try CanvasCompRevision.writePins([VisualPin(revision: 1, target: .init(element: "home-go"), note: "Make it bigger", id: "t1", status: "open")],
                                         intakeDirectory: intake, visualID: "settings", revision: 1)

        let export = try PlanExporter.export(plan: "# Plan\n\n```fd-visual id=settings\nSettings screen\n```\n", slug: "settings",
                                             intakeID: "intake-1", store: DiskVisualStore(intakeDirectory: intake), blockStates: [:])
        XCTAssertEqual(export.file("visuals/settings/export/home@phone.html")?.data, page, "the stored export, as it was stored")
        XCTAssertNotNil(export.file("visuals/settings/export/assets/kit.css"))
        XCTAssertEqual(export.file("visuals/settings/snapshot@home-phone.png")?.data, Data("PNG".utf8))
        let pins = try JSONDecoder().decode(VisualPins.self, from: XCTUnwrap(export.file("visuals/settings/pins.json")).data)
        XCTAssertEqual(pins.pins.map(\.note), ["Make it bigger"])
        let readme = String(decoding: try XCTUnwrap(export.file("visuals/settings/README.md")).data, as: UTF8.self)
        XCTAssertTrue(readme.contains("open `export/home@phone.html`"), readme)
        let md = String(decoding: try XCTUnwrap(export.file("plan.md")).data, as: UTF8.self)
        XCTAssertTrue(md.contains("![Settings screen](visuals/settings/snapshot@home-phone.png)"), md)

        let result = try await RepoCommitter().commit(export, repo: repo)
        XCTAssertTrue(result.paths.contains("docs/plans/settings/visuals/settings/export/home@phone.html"))
        let committed = try await git(repo, "show", "HEAD:docs/plans/settings/visuals/settings/export/home@phone.html")
        XCTAssertEqual(Data(committed.utf8), page)
        let names = try await git(repo, "show", "--name-only", "--format=", "HEAD")
        XCTAssertTrue(names.split(separator: "\n").allSatisfy { $0.hasPrefix("docs/plans/settings/") }, names)
    }
}
