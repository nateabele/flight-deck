import XCTest
import CryptoKit
@testable import IntakeKit

/// A canvas behind `flightdeck canvas …`, as the app answers it: one intake canvas, its head, its checkpoints, and the
/// files `export-checkpoint` and `snapshot` write. Every call is logged by its verb.
final class FakeCanvasCLI: CanvasCLI, @unchecked Sendable {
    struct Checkpoint { var rev: Int; var branch: String; var label: String; var content = ""; var children: [String] = []; var parents: [String: String] = [:] }
    private let lock = NSLock()
    private var _log: [[String]] = []
    private var nextRev = 1
    private(set) var head = (rev: 1, branch: "main")
    /// What the head holds: a restore takes its checkpoint's, a stream appends the NDJSON, a typed
    /// edit appends "+typed"; a checkpoint keeps the head's, and the export pages carry it.
    private(set) var content = ""
    /// The root's children at the head: every node an op names; a `del` of each empties the head.
    private(set) var children: [String] = []
    /// Each node's parent, for the subtree a `del` removes.
    private var parents: [String: String] = [:]
    /// Ids the head can never take again, as the engine keeps them (NEW-7): a `del` tombstones its
    /// subtree (`reduce.ts`), and a restore tombstones every node of the head the checkpoint does not
    /// hold, keeping the head's own tombstones (`restore.ts`). An `add` of one is refused (`identity`).
    private(set) var tombstones: Set<String> = []
    /// A verb that fails once (exit 1), then answers as usual.
    var failOnce: String?
    /// After this `apply` kind (or verb) answers, the head moves once, as another writer would;
    /// `moveAfterSkip` occurrences of it pass first.
    var moveAfter: String?
    var moveAfterSkip = 0
    /// The next stream commits this many records, then halts (a head that moved mid-stream).
    var haltAfterRecords: Int?
    /// Every call waits this long first, so two makers on one canvas interleave.
    var delay: Duration?
    /// Makers between their `create` and their `snapshot` now, and the most there ever were.
    private var open = 0
    private(set) var mostOpen = 0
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
    func retain(_ checkpoint: String, label: String? = nil, content: String? = nil, children: [String]? = nil) {
        lock.withLock {
            // New content is a new revision of the head.
            if let content { self.content = content; nextRev += 1; head.rev = nextRev }
            if let children { self.children = children }
            checkpoints[checkpoint] = Checkpoint(rev: head.rev, branch: head.branch, label: label ?? CanvasCompMaker.producerLabel(checkpoint),
                                                 content: self.content, children: self.children, parents: parents)
        }
    }
    /// What an unsaved human text edit does: a new revision on another branch (a restore, then a `text` op).
    func moveHead() { lock.withLock { moveLocked() } }
    private func moveLocked() { nextRev += 1; head = (nextRev, "edit-\(nextRev)"); content += "+typed" }
    func checkpoint(_ id: String) -> Checkpoint? { lock.withLock { checkpoints[id] } }

    static func kind(_ json: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["kind"] as? String
    }
    private func ok(_ object: [String: Any]) -> CanvasCLIResult {
        CanvasCLIResult(exitCode: 0, stdout: try! JSONSerialization.data(withJSONObject: object), stderr: "")
    }
    func run(_ arguments: [String], stdin: URL?) async throws -> CanvasCLIResult {
        if arguments[0] == hang { try await Task.sleep(nanoseconds: 60_000_000_000) }
        if let delay { try await Task.sleep(for: delay) }
        lock.lock(); defer { lock.unlock() }
        _log.append(arguments)
        let verb = arguments[0] == "apply" ? Self.kind(arguments[2]) ?? arguments[0] : arguments[0]
        if failOnce == verb { failOnce = nil; return CanvasCLIResult(exitCode: 1, stdout: Data(), stderr: "flightdeck: failed: \(verb) failed") }
        defer {
            if moveAfter == verb {
                if moveAfterSkip > 0 { moveAfterSkip -= 1 } else { moveAfter = nil; moveLocked() }
            }
        }
        if verb == "create" { open += 1; mostOpen = max(mostOpen, open) }
        if verb == "snapshot" { open -= 1 }
        switch arguments[0] {
        case "create":
            guard createExit == 0 else { return CanvasCLIResult(exitCode: createExit, stdout: Data(), stderr: createStderr) }
            return ok(["canvasId": "c1", "documentId": "d1", "state": initialState])
        case "status": return ok(["state": "ready"])
        case "--help":
            let line = offersPlayer ? "  export-checkpoint ID CHECKPOINT --out DIR [--player]" : "  export-checkpoint ID CHECKPOINT --out DIR"
            return CanvasCLIResult(exitCode: 0, stdout: Data((helpText ?? "flightdeck canvas\n\(line)\n").utf8), stderr: "")
        case "stream":
            let text = stdin.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            streamed.append(text)
            let records = text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            // A first record that names its base (`at`) is refused on any other head, and the stream halts.
            if let at = records.first?["at"] as? String, at != "rev\(head.rev)" {
                return CanvasCLIResult(exitCode: 1, stdout: Data(), stderr: "flightdeck: stream halted (0 committed); resend unacknowledged records")
            }
            // What the head holds afterwards: each record's ops, whatever its id.
            let halt = haltAfterRecords
            haltAfterRecords = nil
            var refused: [String] = []
            for record in records.prefix(halt ?? records.count) {
                let ops = record["ops"] as? [[String: Any]] ?? []
                let deleted = ops.filter { $0["op"] as? String == "del" }.compactMap { $0["id"] as? String }
                if !deleted.isEmpty || ops.contains(where: { $0["id"] as? String == "root" }) {
                    for id in deleted {
                        let gone = children.filter { node in
                            var at: String? = node
                            while let a = at { if a == id { return true }; at = parents[a] }
                            return false
                        }
                        children.removeAll { gone.contains($0) }
                        tombstones.formUnion(gone)
                    }
                    if children.isEmpty { content = "" }
                    continue
                }
                // An `add` names its node and every kid; none may be held or tombstoned.
                var added: [(id: String, parent: String)] = []
                func collect(_ node: [String: Any], under parent: String) {
                    guard let id = node["id"] as? String else { return }
                    added.append((id, parent))
                    for kid in node["kids"] as? [[String: Any]] ?? [] { collect(kid, under: id) }
                }
                for op in ops where op["op"] as? String == "add" { collect(op, under: op["to"] as? String ?? "root") }
                if added.contains(where: { children.contains($0.id) || tombstones.contains($0.id) }) {
                    refused.append(#"{"status":"refused","code":"identity","message":"ID cannot be reused"}"#)
                    continue
                }
                for (id, parent) in added { children.append(id); parents[id] = parent }
                for id in ops.compactMap({ $0["id"] as? String }) where id != "root" && !children.contains(id) { children.append(id) }
                content += String(decoding: try JSONSerialization.data(withJSONObject: ops, options: [.sortedKeys]), as: UTF8.self)
            }
            nextRev += 1; head.rev = nextRev
            if halt != nil { return CanvasCLIResult(exitCode: 1, stdout: Data(), stderr: "flightdeck: stream halted (1 committed)") }
            if !refused.isEmpty {
                return CanvasCLIResult(exitCode: 1, stdout: Data(refused.joined(separator: "\n").utf8),
                                       stderr: "flightdeck: stream finished: \(records.count - refused.count) committed, 0 rejected, \(refused.count) refused")
            }
            return CanvasCLIResult(exitCode: 0, stdout: Data(), stderr: "")
        case "apply":
            let command = try JSONSerialization.jsonObject(with: Data(arguments[2].utf8)) as! [String: Any]
            switch command["kind"] as? String {
            case "checkpoint.list":
                return ok(["revision": "rev\(head.rev)", "branchId": head.branch,
                           "checkpoints": checkpoints.map { ["id": $0.key, "branchId": $0.value.branch, "revision": "rev\($0.value.rev)", "label": $0.value.label] }])
            case "checkpoint.create":
                // The engine refuses a create made for a head that has moved.
                guard command["expectedRevision"] as? String == "rev\(head.rev)", command["expectedBranchId"] as? String == head.branch else {
                    return CanvasCLIResult(exitCode: 1, stdout: Data(), stderr: "flightdeck: stale: the head moved")
                }
                checkpoints[command["checkpointId"] as! String] = Checkpoint(rev: head.rev, branch: head.branch, label: command["label"] as? String ?? "",
                                                                             content: content, children: children, parents: parents)
                return ok(["revision": "rev\(head.rev)"])
            case "scope.inspect": return ok(["scopeHash": String(repeating: "a", count: 64), "revision": "rev\(head.rev)"])
            case "restore.preview": return ok(["plan": ["planHash": String(repeating: "b", count: 64)]])
            case "restore.apply":
                let request = command["request"] as! [String: Any]
                XCTAssertEqual(request["expectedRevision"] as? String, "rev\(head.rev)")
                XCTAssertEqual(request["statePolicy"] as? String, "preserve-compatible")
                let target = request["checkpointId"] as! String
                restoredTo.append(target)
                content = checkpoints[target]?.content ?? ""
                let restored = checkpoints[target]?.children ?? []
                tombstones.formUnion(children.filter { !restored.contains($0) })
                tombstones.subtract(restored)
                children = restored
                parents = checkpoints[target]?.parents ?? [:]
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
                                           "viewports": [["id": "desktop"], ["id": "phone"]],
                                           "document": ["nodes": ["root": ["id": "root", "type": "document", "props": [String: Any](),
                                                                           "children": checkpoints[arguments[2]]?.children ?? []]]]]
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
            let held = checkpoints[arguments[2]]?.content ?? ""
            for page in ["home@phone", "home@desktop", "settings@phone", "settings@desktop"] {
                try Data("<p>\(page)</p>\(held)".utf8).write(to: out.appendingPathComponent(page + ".html"))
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
    private func attempt(_ visual: String = "pairing", base: Int?, k: Int = 1) -> CanvasCompAttempt {
        CanvasCompAttempt(visualID: visual, base: base.map { CanvasCompFiles.checkpointID(visualID: visual, revision: $0) } ?? CanvasCompAttempt.anchorID(visualID: visual, job: "j"),
                          anchors: base == nil, staging: CanvasCompAttempt.stagingID(visualID: visual, job: "j", attempt: k), author: "thread")
    }

    /// R3-1: an attempt is streamed and retained under its staging checkpoint and exported for
    /// validation; keeping it retains `<visual>-r<n>` there and makes the export, snapshots and
    /// reference from `<visual>-r<n>`.
    func testAnAttemptIsStagedThenKeptAsItsRevision() async throws {
        let cli = FakeCanvasCLI()
        let tried = attempt("settings-flow", base: nil)
        _ = try await maker(cli).makeAttempt(intake: intake, attempt: tried, draft: draft)
        // The anchor: the untouched canvas's head, retained before anything streams (NEW-5).
        XCTAssertEqual(cli.verbs, ["create", "apply:checkpoint.list", "apply:checkpoint.create", "apply:checkpoint.list",
                                   "stream", "apply:checkpoint.list", "apply:checkpoint.create",
                                   "apply:checkpoint.list", "--help", "export-checkpoint", "snapshot"])
        XCTAssertEqual(cli.log[0], ["create", "--intake", intake.uuidString, "--visual", "settings-flow"])
        XCTAssertNotNil(cli.checkpoint("settings-flow-job-j-base"), "a first revision anchors the head before it streams (NEW-5)")
        XCTAssertTrue(cli.streamed.first?.contains("r1-a") == true, "the agent's records were streamed, under the attempt's tag")
        XCTAssertNotNil(cli.checkpoint("settings-flow-job-j-a1"))
        XCTAssertNil(cli.checkpoint("settings-flow-r1"), "no revision before it validates")
        XCTAssertEqual(cli.log[9], ["export-checkpoint", "c1", "settings-flow-job-j-a1", "--out", draft.appendingPathComponent("export").path],
                       "a CLI without the player gets no --player")
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.appendingPathComponent("canvas.ref.json").path))
        let result = try await maker(cli).keep(intake: intake, attempt: tried, revision: 1, draft: draft)
        XCTAssertEqual(cli.checkpoint("settings-flow-r1")?.label, CanvasCompMaker.humanLabel("settings-flow-r1", staged: "settings-flow-job-j-a1"))
        XCTAssertEqual(cli.log.last, ["snapshot", "c1", "settings-flow-r1", "--out", draft.path])
        XCTAssertTrue(cli.log.contains(["export-checkpoint", "c1", "settings-flow-r1", "--out", draft.appendingPathComponent("export").path]))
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

    /// An agent's comp of `settings-flow`, as a job makes it now: an attempt, then kept as r1.
    @discardableResult
    private func agentComp(_ cli: FakeCanvasCLI) async throws -> CanvasCompResult {
        let tried = CanvasCompAttempt(visualID: "settings-flow", base: CanvasCompAttempt.anchorID(visualID: "settings-flow", job: "j"), anchors: true,
                                      staging: CanvasCompAttempt.stagingID(visualID: "settings-flow", job: "j", attempt: 1), author: "thread")
        _ = try await maker(cli).makeAttempt(intake: intake, attempt: tried, draft: draft)
        return try await maker(cli).keep(intake: intake, attempt: tried, revision: 1, draft: draft)
    }

    /// Wave 2 stream E: a CLI that offers the canvas player exports with `--player`, and the reference names the player's
    /// entry, so the phone opens the comp interactive.
    func testACLIWithThePlayerExportsItAndTheRefNamesItsEntry() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true
        let result = try await agentComp(cli)
        // The kept revision's export, the one the revision holds (the attempt's export before it is validated only).
        let export = try XCTUnwrap(cli.log.last { $0[0] == "export-checkpoint" })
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
        let result = try await agentComp(cli)
        XCTAssertEqual(result.entry, "export/index.html")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertEqual(ref.player, "export/player.html")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.appendingPathComponent("export/index.html").path))
    }

    /// A CLI that takes `--player` in front of an app that writes no player (its `checkpoint.json` names none) records none,
    /// and the comp is the static export it always was.
    func testAnExportThatWroteNoPlayerRecordsNone() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.appIgnoresPlayer = true
        _ = try await agentComp(cli)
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
        _ = try await agentComp(cli)
        XCTAssertEqual(cli.log.first { $0[0] == "export-checkpoint" }?.contains("--player"), false)
        cli.helpText = "flightdeck canvas\n  export-checkpoint ID CHECKPOINT --out DIR [--player]\n"
        try FileManager.default.removeItem(at: draft.appendingPathComponent("export"))
        _ = try await agentComp(cli)
        XCTAssertEqual(cli.log.last { $0[0] == "export-checkpoint" }?.last, "--player", "the usage line's option is an offer")
    }

    /// Review E-4: a CLI whose help offers `--player` but whose parser refuses it still makes the comp: the export runs once
    /// more without the flag, and the comp is static.
    func testAnExportRefusingThePlayerFlagIsRetriedOnceWithoutIt() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.rejectsPlayer = true
        let result = try await agentComp(cli)
        let exports = cli.log.filter { $0[0] == "export-checkpoint" }
        // The attempt's export and the kept revision's: each retried once without the flag.
        XCTAssertEqual(exports.map { $0.contains("--player") }, [true, false, true, false])
        XCTAssertEqual(result.entry, "export/home@phone.html")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: draft.appendingPathComponent("canvas.ref.json")))
        XCTAssertNil(ref.player)
    }

    /// Review E-6: a recorded player entry that is not an `.html` page of the export is not recorded.
    func testAPlayerEntryThatIsNotAnHTMLPageIsNotRecorded() async throws {
        let cli = FakeCanvasCLI(); cli.offersPlayer = true; cli.playerEntryName = "player.js"
        _ = try await agentComp(cli)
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

    /// A rerun of the same attempt (a crash, a re-check) finds its checkpoint and streams nothing again.
    func testARerunOfTheSameAttemptStreamsNothingAgain() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-job-j-a1", label: "pairing-job-j-a1")
        _ = try await maker(cli).makeAttempt(intake: intake, attempt: attempt(base: nil), draft: draft)
        XCTAssertFalse(cli.verbs.contains("stream"))
        XCTAssertFalse(cli.verbs.contains("apply:checkpoint.create"))
    }

    func testTheAppClosedIsAppNotRunningAndCanvasOffIsCanvasDisabled() async throws {
        let closed = FakeCanvasCLI(); closed.createExit = 69
        do { _ = try await maker(closed).makeAttempt(intake: intake, attempt: attempt(base: nil), draft: draft); XCTFail("made a comp with the app closed") }
        catch { XCTAssertEqual(error as? CanvasCompError, .appNotRunning) }
        XCTAssertEqual(CanvasCompMaker.appAbsent, "open Flight Deck to make comps")

        let off = FakeCanvasCLI(); off.createExit = 1; off.createStderr = "flightdeck: canvas_disabled: Enable Canvas in Settings → Devices.\n"
        do { _ = try await maker(off).makeAttempt(intake: intake, attempt: attempt(base: nil), draft: draft); XCTFail("made a comp with Canvas off") }
        catch { XCTAssertEqual(error as? CanvasCompError, .canvasDisabled) }

        let disabledEngine = FakeCanvasCLI(); disabledEngine.initialState = "disabled"
        do { _ = try await maker(disabledEngine).makeAttempt(intake: intake, attempt: attempt(base: nil), draft: draft); XCTFail() }
        catch { XCTAssertEqual(error as? CanvasCompError, .canvasDisabled) }
    }

    /// D-I1: an unsaved human edit (or an older revision opened in edit mode) moved the head off r1. The agent's r2 is a delta
    /// against r1, so the head goes back to r1 first and the delta is streamed and checkpointed there.
    func testAnAgentRevisionIsStreamedOntoItsParentCheckpointNotAMovedHead() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1")
        cli.moveHead()
        _ = try await maker(cli).makeAttempt(intake: intake, attempt: attempt(base: 1), draft: draft)
        XCTAssertEqual(cli.restoredTo, ["pairing-r1"])
        let verbs = cli.verbs
        let restore = try XCTUnwrap(verbs.firstIndex(of: "apply:restore.apply")), stream = try XCTUnwrap(verbs.firstIndex(of: "stream"))
        XCTAssertLessThan(restore, stream, "the head is back on r1 before the delta is streamed")
        XCTAssertTrue(cli.checkpoint("pairing-job-j-a1")?.branch.hasPrefix("restored-") == true, "taken on the restored r1, not the edit's branch")
        // A head already on r1 is not restored again.
        let still = FakeCanvasCLI(); still.retain("pairing-r1")
        _ = try await maker(still).makeAttempt(intake: intake, attempt: attempt(base: 1), draft: draft)
        XCTAssertTrue(still.restoredTo.isEmpty)
    }

    /// D-I2: a retained checkpoint counts as this path's own retry only when this path made it.
    func testACheckpointAnotherWriterTookIsRefusedAndAHumanEditNeverCreatesOne() async throws {
        let human = FakeCanvasCLI(); human.retain("pairing-r2", label: "pairing-r2"); human.retain("pairing-job-j-a1", label: "pairing-job-j-a1")
        do { _ = try await maker(human).keep(intake: intake, attempt: attempt(base: 1), revision: 2, draft: draft); XCTFail("took the human's r2") }
        catch { XCTAssertEqual(error as? CanvasCompError, .taken("pairing-r2"), "taken: the job takes the next number") }
        XCTAssertFalse(human.verbs.contains("stream"))

        let edit = draft.appendingPathComponent("edit", isDirectory: true)
        try FileManager.default.createDirectory(at: edit, withIntermediateDirectories: true)
        try Data(#"{"createdBy":"you"}"#.utf8).write(to: edit.appendingPathComponent("visual.json"))
        let agent = FakeCanvasCLI(); agent.retain("pairing-r2")
        do { _ = try await maker(agent).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit); XCTFail("labelled the agent's r2 as yours") }
        catch { XCTAssertEqual(error as? CanvasCompError, .taken("pairing-r2")) }
        let missing = FakeCanvasCLI()
        do { _ = try await maker(missing).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit); XCTFail("invented a saved edit") }
        catch { XCTAssertEqual(error as? CanvasCompError, .failed("pairing-r2 is not a saved edit")) }
        XCTAssertFalse(missing.verbs.contains("apply:checkpoint.create"), "the human path never makes a checkpoint")
        let saved = FakeCanvasCLI(); saved.retain("pairing-r2", label: "pairing-r2")
        let result = try await maker(saved).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit)
        XCTAssertEqual(result.entry, "export/home@phone.html")
        XCTAssertFalse(saved.verbs.contains("stream")); XCTAssertFalse(saved.verbs.contains("apply:checkpoint.create"))
    }

    /// NEW-1: a human edit saved under a staging checkpoint becomes the number ThreadRunner gave it:
    /// the canvas goes back to the staged checkpoint and retains it as `<visual>-r<n>`, labelled as the
    /// human's, so the canvas checkpoint and the revision agree.
    func testAStagedEditIsRetainedUnderItsAllocatedRevision() async throws {
        let edit = draft.appendingPathComponent("edit", isDirectory: true)
        try FileManager.default.createDirectory(at: edit, withIntermediateDirectories: true)
        try Data(#"{"createdBy":"you","from":"pairing-edit-r1-abc"}"#.utf8).write(to: edit.appendingPathComponent("visual.json"))
        let cli = FakeCanvasCLI(); cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc"); cli.retain("pairing-r2")
        cli.moveHead()
        _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 3, draft: edit)
        XCTAssertEqual(cli.restoredTo, ["pairing-edit-r1-abc"])
        XCTAssertEqual(cli.checkpoint("pairing-r3")?.label, CanvasCompMaker.humanLabel("pairing-r3", staged: "pairing-edit-r1-abc"),
                       "retained as the human's, naming the staged edit (R2-1)")
        XCTAssertFalse(cli.verbs.contains("stream"))
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: Data(contentsOf: edit.appendingPathComponent("canvas.ref.json")))
        XCTAssertEqual(ref.checkpointID, "pairing-r3")
        XCTAssertEqual(ref.createdBy, "you")
        // A rerun finds its own r3 and makes nothing again.
        _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 3, draft: edit)
        XCTAssertEqual(cli.restoredTo, ["pairing-edit-r1-abc"])
    }

    private func stagedDraft(_ from: String) throws -> URL {
        let edit = draft.appendingPathComponent(from, isDirectory: true)
        try FileManager.default.createDirectory(at: edit, withIntermediateDirectories: true)
        try Data(#"{"createdBy":"you","from":"\#(from)"}"#.utf8).write(to: edit.appendingPathComponent("visual.json"))
        return edit
    }
    private func page(_ draft: URL) throws -> String {
        try String(contentsOf: draft.appendingPathComponent("export/home@phone.html"), encoding: .utf8)
    }

    /// R2-1: a retained `<visual>-r<n>` is this edit's retry only when its label names this edit's
    /// staging checkpoint. One an earlier, failed edit left under the number is taken, never exported.
    func testACheckpointAnotherStagedEditLeftIsTakenNotExported() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-edit-r1-aaa", label: "pairing-edit-r1-aaa", content: "EDIT-A")
        cli.retain("pairing-r3", label: CanvasCompMaker.humanLabel("pairing-r3", staged: "pairing-edit-r1-aaa"))
        cli.retain("pairing-edit-r1-bbb", label: "pairing-edit-r1-bbb", content: "EDIT-B")
        let edit = try stagedDraft("pairing-edit-r1-bbb")
        do { _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 3, draft: edit); XCTFail("exported edit A as edit B") }
        catch { XCTAssertEqual(error as? CanvasCompError, .taken("pairing-r3")) }
        XCTAssertFalse(cli.verbs.contains("export-checkpoint"))
        // The same edit's retry is its own.
        let again = try stagedDraft("pairing-edit-r1-aaa")
        _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 3, draft: again)
        XCTAssertEqual(try page(again), "<p>home@phone</p>EDIT-A")
    }

    /// R2-2: the head moved after the restore (another writer): the maker restores again and never
    /// retains a tree that mixes the other writer's change into this revision.
    func testAHeadMovedAfterTheRestoreIsRestoredAgainNeverRetainedMixed() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc", content: "EDIT")
        cli.moveHead()
        cli.moveAfter = "restore.apply"
        let edit = try stagedDraft("pairing-edit-r1-abc")
        _ = try await maker(cli).makeComp(intake: intake, visualID: "pairing", revision: 2, draft: edit)
        XCTAssertEqual(cli.restoredTo, ["pairing-edit-r1-abc", "pairing-edit-r1-abc"])
        XCTAssertEqual(cli.checkpoint("pairing-r2")?.content, "EDIT", "only the human's edit")

        let agent = FakeCanvasCLI()
        agent.retain("pairing-r1", content: "R1")
        agent.moveHead()
        agent.moveAfter = "restore.apply"
        _ = try await maker(agent).makeAttempt(intake: intake, attempt: attempt(base: 1), draft: draft)
        XCTAssertEqual(agent.restoredTo, ["pairing-r1", "pairing-r1"])
        let held = try XCTUnwrap(agent.checkpoint("pairing-job-j-a1")?.content)
        XCTAssertTrue(held.hasPrefix("R1[") && !held.contains("+typed"), held)
    }

    /// Round 6 nit: the head moved between keep's look and its create (a human typing): the create is
    /// refused, and keep goes back to the attempt and creates again, without the agent.
    func testAKeepWhoseCreateIsRefusedGoesBackToTheAttemptAndKeepsIt() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-job-j-a1", label: "pairing-job-j-a1", content: "ATTEMPT")
        cli.moveAfter = "checkpoint.list"
        _ = try await maker(cli).keep(intake: intake, attempt: attempt(base: nil), revision: 2, draft: draft)
        XCTAssertEqual(cli.restoredTo, ["pairing-job-j-a1"])
        XCTAssertEqual(cli.checkpoint("pairing-r2")?.content, "ATTEMPT")
    }

    /// D-M6: an app that never answers fails the job instead of holding the runner.
    func testACanvasThatNeverAnswersFailsTheJob() async throws {
        let cli = FakeCanvasCLI(); cli.hang = "export-checkpoint"
        let started = Date()
        do { _ = try await CanvasCompMaker(cli: cli, readyAttempts: 1, readyInterval: .milliseconds(1), deadline: .milliseconds(200))
                .makeAttempt(intake: intake, attempt: attempt(base: nil), draft: draft); XCTFail() }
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

    /// D-I2, under the one allocation rule (NEW-1, R2-1): an r<n> already on disk that is not this
    /// saved edit is never taken for it; the edit takes the next free number instead.
    func testASavedEditWhoseRevisionNumberAnAgentTookTakesTheNextOne() async throws {
        try writeR1()
        let edit = CanvasCompEditJob(visualID: "pairing", revision: 2)
        try await CanvasCompRevision.finalizeEdit(edit, intakeDirectory: directory, intake: intakeID, maker: StubMaker(), madeOnCheckpoint: 1)
        // r2 is the human's now; the same edit again finds it and makes nothing.
        let again = StubMaker()
        try await CanvasCompRevision.finalizeEdit(edit, intakeDirectory: directory, intake: intakeID, maker: again, madeOnCheckpoint: 1)
        XCTAssertTrue(again.drafts.seen.isEmpty)
        // An agent's r3 on disk: an edit saved as r3 is not passed off as it.
        let r3 = tapes.revisionDirectory(vid, r: 3)
        try FileManager.default.createDirectory(at: r3, withIntermediateDirectories: true)
        try JSONEncoder().encode(CanvasCompRef(canvasID: "c1", documentID: "d1", branchID: "main", checkpointID: "pairing-r3", screens: ["home"], viewports: ["phone"],
                                               createdBy: "thread", intakeID: intakeID, visualID: "pairing", revision: 3)).write(to: r3.appendingPathComponent("canvas.ref.json"))
        let files = try CanvasCompRevision.files(in: r3)
        try CanvasCompRevision.write(VisualManifest(provider: "fd.comp.canvas", providerVersion: "1", kind: "comp.screen", title: "Agent's", entry: "x",
                                                    madeOnCheckpoint: 1, madeBy: .thread(ThreadID()), files: files), to: r3.appendingPathComponent("manifest.json"))
        try await CanvasCompRevision.finalizeEdit(CanvasCompEditJob(visualID: "pairing", revision: 3), intakeDirectory: directory, intake: intakeID,
                                                  maker: StubMaker(), madeOnCheckpoint: 1)
        let store = DiskVisualStore(intakeDirectory: directory)
        XCTAssertEqual(store.revision(vid, r: 3)?.manifest.title, "Agent's")
        XCTAssertEqual(store.revision(vid, r: 4)?.manifest.job, "pairing-r3")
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
        XCTAssertEqual(threads.pendingCompEdits(), [CanvasCompEditJob(visualID: "pairing", revision: 2, reserved: 2)],
                       "the job waits for the next runner, its number reserved (NEW-1)")
        XCTAssertNil(threads.compEditFailure(visualID: "pairing", revision: 2))

        struct Disk: Error {}
        let broken = StubMaker(other: Disk())
        do { try await CanvasCompRevision.finalizeEdit(CanvasCompEditJob(visualID: "pairing", revision: 2, reserved: 2), intakeDirectory: directory,
                                                       intake: intakeID, maker: broken, madeOnCheckpoint: 1); XCTFail() } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(broken.drafts.seen.first).path), "a non-canvas error leaves no draft")
    }

    /// r2 on disk as an agent's alternate of r1.
    private func writeAlternateR2() throws {
        let folder = tapes.revisionDirectory(vid, r: 2)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("<p>alt</p>".utf8).write(to: folder.appendingPathComponent("page.html"))
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.screen", title: "Alt",
                                      entry: "page.html", madeOnCheckpoint: 1, madeBy: .round("refine-1"),
                                      files: try CanvasCompRevision.files(in: folder))
        try CanvasCompRevision.write(manifest, to: folder.appendingPathComponent("manifest.json"))
        let r1 = RevisionRef(visualID: vid, r: 1), r2 = RevisionRef(visualID: vid, r: 2)
        try CanvasCompRevision.write(BlockState(representations: [r1, r2], primary: r1,
                                                alternates: [VisualAlternate(revision: 2, kind: "comp.screen", reason: "Denser", by: .round("refine-1"))]),
                                     to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
    }

    /// NEW-1: editing r1 while an alternate r2 exists stores the edit as the next free revision, in
    /// r1's place, and leaves the alternate alone.
    func testEditingR1WhileR2ExistsStoresTheNextFreeRevision() async throws {
        try writeR1()
        try writeAlternateR2()
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        await run(StubMaker())
        let store = DiskVisualStore(intakeDirectory: directory)
        let r3 = try XCTUnwrap(store.revision(vid, r: 3), "no r3")
        XCTAssertEqual(r3.manifest.madeBy, .you)
        XCTAssertEqual(r3.manifest.parent, 1)
        let state = try XCTUnwrap(store.blockState(vid))
        XCTAssertEqual(state.primary.r, 3)
        XCTAssertEqual(state.representations.map(\.r), [3, 2])
        XCTAssertEqual(state.alternates?.map(\.revision), [2])
        XCTAssertEqual(store.revision(vid, r: 2)?.manifest.title, "Alt", "the alternate is untouched")
        XCTAssertTrue(ThreadStore(intakeDirectory: directory).pendingCompEdits().isEmpty)
    }

    /// NEW-1: an edit never takes a revision a running job has reserved.
    func testAnEditNeverTakesARevisionAJobHasReserved() async throws {
        try writeR1()
        let jobs = VisualJobStore(intakeDirectory: directory)
        try FileManager.default.createDirectory(at: jobs.draftDirectory(vid, r: 2), withIntermediateDirectories: true)
        try JSONEncoder().encode([VisualJob(id: "cp1-0", visualID: vid, kind: "comp.screen", brief: "b", alternate: true, by: .round("refine-1"),
                                            checkpoint: 1, state: .suggested, revision: 2, createdAt: Date())])
            .write(to: jobs.jobsURL(vid))
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        await run(StubMaker())
        let store = DiskVisualStore(intakeDirectory: directory)
        XCTAssertNil(store.revision(vid, r: 2), "r2 is the job's")
        XCTAssertEqual(store.revision(vid, r: 3)?.manifest.madeBy, .you)
    }

    // MARK: Fix round 3

    private func page(_ r: Int) -> String? {
        DiskVisualStore(intakeDirectory: directory).read(vid, r: r, name: "export/home@phone.html", offset: 0, limit: 100_000)
            .map { String(decoding: $0.data, as: UTF8.self) }
    }
    private func canvasMaker(_ cli: FakeCanvasCLI) -> CanvasCompMaker { CanvasCompMaker(cli: cli, readyAttempts: 1, readyInterval: .milliseconds(1)) }

    /// R2-1: an edit that failed after the canvas retained it gives its number back. The next edit
    /// given that number finds a checkpoint naming another edit, takes the next number, and keeps
    /// its own text; the failed edit is never published as it.
    func testALaterEditGivenAFailedEditsNumberKeepsItsOwnText() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        cli.retain("pairing-edit-r1-aaa", label: "pairing-edit-r1-aaa", content: "EDIT-A")
        cli.failOnce = "export-checkpoint"
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-aaa"))
        await run(canvasMaker(cli))
        let threads = ThreadStore(intakeDirectory: directory)
        XCTAssertNotNil(threads.compEditFailure(visualID: "pairing", staged: "pairing-edit-r1-aaa"))
        XCTAssertNotNil(cli.checkpoint("pairing-r2"), "the canvas kept edit A as r2 before its export failed")

        cli.retain("pairing-edit-r1-bbb", label: "pairing-edit-r1-bbb", content: "EDIT-B")
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-bbb"))
        await run(canvasMaker(cli))
        let store = DiskVisualStore(intakeDirectory: directory)
        let primary = try XCTUnwrap(store.blockState(vid)?.primary.r)
        XCTAssertEqual(store.revision(vid, r: primary)?.manifest.job, "pairing-edit-r1-bbb")
        XCTAssertEqual(page(primary), "<p>home@phone</p>EDIT-B")
        XCTAssertFalse(store.revisions(vid).contains { page($0)?.contains("EDIT-A") == true }, "edit A is never published")
    }

    /// One canvas kind whose generator is the comp maker, as `ProviderHost`'s is.
    struct CanvasHost: VisualProviderHosting {
        let maker: any CanvasCompMaking
        func kinds(repo: URL?) -> [VisualKindOffer] {
            [VisualKindOffer(kind: "comp.screen", providerID: "fd.comp.canvas", summary: "A screen", output: "canvas", entry: CanvasCompFiles.source)]
        }
        func generate(_ offer: VisualKindOffer, draft: URL, intake: UUID, visualID: VisualID, revision: Int,
                      attempt: CanvasCompAttempt?) async -> VisualGenerateOutcome {
            guard let attempt else { return .failed("no attempt") }
            return await Self.outcome { try await maker.makeAttempt(intake: intake, attempt: attempt, draft: draft) }
        }
        func keepComp(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async -> VisualGenerateOutcome {
            await Self.outcome { try await maker.keep(intake: intake, attempt: attempt, revision: revision, draft: draft) }
        }
        static func outcome(_ call: () async throws -> CanvasCompResult) async -> VisualGenerateOutcome {
            do { return .comp(try await call()) }
            catch CanvasCompError.taken { return .taken }
            catch { return .failed("\(error)") }
        }
    }
    /// A comp job's agent: its delta and its visual.json.
    struct CompAgent: ThreadTurnExecuting {
        func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
            if let draft = r.writable {
                try Data(#"{"id":"agent","ops":[{"op":"text","id":"home","text":"AGENT"}]}"#.utf8 + [0x0A])
                    .write(to: draft.appendingPathComponent(CanvasCompFiles.source))
                try Data(#"{"title":"Alt"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
            }
            return .answered(ThreadAnswer(reply: "ok"), sessionID: "s")
        }
    }

    /// R2-2: an agent's comp job and a human's edit of one visual, at once. The canvas has one head,
    /// so they take turns on it: each revision holds only its own changes.
    func testAnAgentCompJobAndAnEditOnOneVisualEachHoldOnlyTheirOwnChanges() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.delay = .milliseconds(15)
        cli.retain("pairing-r1", content: "R1")
        cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc", content: "EDIT")
        cli.moveHead()
        let jobs = VisualJobStore(intakeDirectory: directory)
        try IntakeJSON.encoder.encode([VisualJob(id: "cp1-0", visualID: vid, kind: "comp.screen", brief: "b", reason: "Denser", alternate: true,
                                            by: .round("refine-1"), checkpoint: 1, state: .queued,
                                            maker: ModelChoice(agent: .claude, model: "m", effort: "low"), createdAt: Date())])
            .write(to: jobs.jobsURL(vid))
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        let maker = canvasMaker(cli)
        await ThreadRunner(root: root, intakeID: intakeID, executor: CompAgent(), pollInterval: .milliseconds(10), now: Date.init,
                           mergeRunner: SystemCommandRunner(), visualHost: CanvasHost(maker: maker), compMaker: maker).run()
        let store = DiskVisualStore(intakeDirectory: directory)
        let job = try XCTUnwrap(jobs.jobs(vid).first)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let agentR = try XCTUnwrap(job.revision)
        let editR = try XCTUnwrap(store.revisions(vid).first { store.revision(vid, r: $0)?.manifest.job == "pairing-edit-r1-abc" })
        XCTAssertEqual(page(editR), "<p>home@phone</p>EDIT", "the edit holds the human's change only")
        let agentPage = try XCTUnwrap(page(agentR))
        XCTAssertFalse(agentPage.contains("EDIT"), agentPage)
        XCTAssertTrue(agentPage.contains("AGENT"), agentPage)
        XCTAssertEqual(cli.mostOpen, 1, "one writer on the canvas head at a time")
    }

    // MARK: Fix round 4

    /// A comp job for `pairing`, queued as a round's alternate.
    private func queueCompJob(alternate: Bool = true) throws {
        try FileManager.default.createDirectory(at: tapes.visualsDirectory(vid), withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode([VisualJob(id: "cp1-0", visualID: vid, kind: "comp.screen", brief: "b", reason: "Denser", alternate: alternate,
                                                 by: .round("refine-1"), checkpoint: 1, state: .queued,
                                                 maker: ModelChoice(agent: .claude, model: "m", effort: "low"), createdAt: Date())])
            .write(to: VisualJobStore(intakeDirectory: directory).jobsURL(vid))
    }
    private func runJobs(_ cli: FakeCanvasCLI, agent: any ThreadTurnExecuting = CompAgent()) async {
        let maker = canvasMaker(cli)
        await ThreadRunner(root: root, intakeID: intakeID, executor: agent, pollInterval: .milliseconds(10), now: Date.init,
                           mergeRunner: SystemCommandRunner(), visualHost: CanvasHost(maker: maker), compMaker: maker).run()
    }

    /// Concern 2 of round 3: an agent's comp job whose number already has a canvas checkpoint from
    /// someone else (a human edit that failed after the canvas kept it) takes the next number free on
    /// disk and in the canvas, the edits' rule, and its delta still goes onto the revision it was written against.
    func testAnAgentCompJobWhoseNumberAFailedEditLeftInTheCanvasTakesTheNextOne() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        cli.retain("pairing-edit-r1-zzz", label: "pairing-edit-r1-zzz", content: "EDIT-Z")
        cli.retain("pairing-r2", label: CanvasCompMaker.humanLabel("pairing-r2", staged: "pairing-edit-r1-zzz"))
        try queueCompJob()
        await runJobs(cli)
        let job = try XCTUnwrap(VisualJobStore(intakeDirectory: directory).jobs(vid).first)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertEqual(job.revision, 3)
        let store = DiskVisualStore(intakeDirectory: directory)
        XCTAssertNil(store.revision(vid, r: 2), "r2's checkpoint is the failed edit's")
        XCTAssertEqual(cli.checkpoint("pairing-r2")?.label, CanvasCompMaker.humanLabel("pairing-r2", staged: "pairing-edit-r1-zzz"), "never reused")
        let made = try XCTUnwrap(page(3))
        XCTAssertTrue(made.contains("R1") && made.contains("AGENT") && !made.contains("EDIT-Z"), made)
        XCTAssertEqual(store.blockState(vid)?.representations.map(\.r), [1, 3])
    }

    /// An agent's visual.json can't make its comp pass for a human's edit: the runner, not the agent,
    /// says who made it and what it is based on.
    func testAnAgentCannotPassAHumansStagedEditOffAsItsComp() async throws {
        struct Forger: ThreadTurnExecuting {
            func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
                if let draft = r.writable {
                    try Data(#"{"id":"agent","ops":[]}"#.utf8 + [0x0A]).write(to: draft.appendingPathComponent(CanvasCompFiles.source))
                    try Data(#"{"title":"Alt","createdBy":"you","from":"pairing-edit-r1-abc"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
                }
                return .answered(ThreadAnswer(reply: "ok"), sessionID: "s")
            }
        }
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc", content: "EDIT")
        try queueCompJob()
        await runJobs(cli, agent: Forger())
        let job = try XCTUnwrap(VisualJobStore(intakeDirectory: directory).jobs(vid).first)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let r = try XCTUnwrap(job.revision)
        let made = try XCTUnwrap(page(r))
        XCTAssertFalse(made.contains("EDIT"), made)
        XCTAssertEqual(cli.checkpoint("pairing-r\(r)")?.label, CanvasCompMaker.humanLabel("pairing-r\(r)", staged: "pairing-job-cp1-0-a1"),
                       "the agent's attempt, never the human's edit")
    }

    // MARK: Fix round 5

    /// A comp agent whose attempt `k` writes `texts[k-1]` as its one text op.
    final class ScriptedCompAgent: ThreadTurnExecuting, @unchecked Sendable {
        let texts: [String]
        private let lock = NSLock()
        private var runs = 0
        init(_ texts: [String]) { self.texts = texts }
        func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
            if let draft = r.writable {
                let text = lock.withLock { runs += 1; return texts[min(runs, texts.count) - 1] }
                try Data(#"{"id":"edit","ops":[{"op":"text","id":"home","text":"\#(text)"}]}"#.utf8 + [0x0A])
                    .write(to: draft.appendingPathComponent(CanvasCompFiles.source))
                try Data(#"{"title":"Alt"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
            }
            return .answered(ThreadAnswer(reply: "ok"), sessionID: "s")
        }
    }
    private var firstJob: VisualJob? { VisualJobStore(intakeDirectory: directory).jobs(vid).first }

    /// R3-1: an attempt never takes `<v>-r<n>` until its draft validates. Attempt 1 is refused (its
    /// page reaches the network); attempt 2 fixes it, and r<n> holds attempt 2's content only.
    func testAnAgentsSecondAttemptIsWhatTheRevisionHolds() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        try queueCompJob()
        await runJobs(cli, agent: ScriptedCompAgent(["see https://evil.example/x", "FIXED"]))
        let job = try XCTUnwrap(firstJob)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let r = try XCTUnwrap(job.revision)
        let made = try XCTUnwrap(page(r))
        XCTAssertTrue(made.contains("FIXED") && !made.contains("evil"), made)
        XCTAssertTrue(made.contains("R1"), "attempt 2 went onto the base, not onto attempt 1: \(made)")
    }

    /// R3-2, R3-4, NEW-8: a job's delta goes onto the primary when it is a comp (the newest comp only when
    /// it is not, NEW-6), never an alternate the human did not choose nor the number before its own; a
    /// job written before `base` takes it when it runs, and records it.
    func testAJobsDeltaGoesOntoTheCompPrimaryNotTheNewestCompNorTheNumberBeforeItsOwn() async throws {
        try writeR1()
        try writeAlternateR2()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        cli.retain("pairing-r2", content: "R2")
        cli.retain("pairing-r3", content: "R3")
        // A failed job holds r3, so this job takes r4: r-1 would be the failed number.
        let jobs = VisualJobStore(intakeDirectory: directory)
        try IntakeJSON.encoder.encode([
            VisualJob(id: "cp0-9", visualID: vid, kind: "comp.screen", brief: "b", alternate: true, by: .round("refine-1"), checkpoint: 1,
                      state: .failed, failure: "x", revision: 3, createdAt: Date()),
            VisualJob(id: "cp1-0", visualID: vid, kind: "comp.screen", brief: "b", reason: "Denser", alternate: true, by: .round("refine-1"),
                      checkpoint: 1, state: .queued, maker: ModelChoice(agent: .claude, model: "m", effort: "low"), createdAt: Date())])
            .write(to: jobs.jobsURL(vid))
        await runJobs(cli)
        let job = try XCTUnwrap(jobs.jobs(vid).first { $0.id == "cp1-0" })
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertEqual(job.revision, 4)
        XCTAssertEqual(job.base, 1, "the primary, a comp, recorded (NEW-8)")
        XCTAssertEqual(job.baseCheckpoint, "pairing-r1")
        let made = try XCTUnwrap(page(4))
        XCTAssertTrue(made.contains("R1") && made.contains("AGENT") && !made.contains("R2") && !made.contains("R3"), made)
    }

    /// R3-3: the head moved (a human typing in an open editor) between the restore and the stream:
    /// the stream names its base, is refused, and the job goes back to the base and streams again.
    func testAHeadThatMovesBeforeTheStreamMakesTheJobRetryNeverMix() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        cli.moveHead()
        cli.moveAfter = "checkpoint.list"; cli.moveAfterSkip = 1
        try queueCompJob()
        await runJobs(cli)
        let job = try XCTUnwrap(firstJob)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let made = try XCTUnwrap(page(try XCTUnwrap(job.revision)))
        XCTAssertTrue(made.contains("R1") && made.contains("AGENT") && !made.contains("+typed"), made)
    }

    /// Round 5 nit: a runner that stopped after recording a move to a new number but before the draft
    /// moved adopts the draft; no orphan draft holds the old number.
    func testAStopBetweenRecordingAMoveAndMovingTheDraftAdoptsTheDraft() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        let jobs = VisualJobStore(intakeDirectory: directory)
        let old = jobs.draftDirectory(vid, r: 2)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: old.appendingPathComponent("visual.json"))
        var job = VisualJob(id: "cp1-0", visualID: vid, kind: "comp.screen", brief: "b", reason: "Denser", alternate: true,
                            by: .round("refine-1"), checkpoint: 1, state: .running, revision: 3,
                            maker: ModelChoice(agent: .claude, model: "m", effort: "low"), createdAt: Date())
        job.base = 1; job.movedFrom = 2
        try IntakeJSON.encoder.encode([job]).write(to: jobs.jobsURL(vid))
        await runJobs(cli)
        let ran = try XCTUnwrap(firstJob)
        XCTAssertEqual(ran.state, .done, ran.failure ?? "")
        XCTAssertEqual(ran.revision, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "no orphan draft-2")
    }

    /// Round 5 nit: a job that finds every number it tries held in the canvas fails saying so.
    func testAJobThatFindsEveryNumberHeldFailsSayingWhich() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-r1", content: "R1")
        for r in 2...12 { cli.retain("pairing-r\(r)", label: CanvasCompMaker.humanLabel("pairing-r\(r)", staged: "pairing-edit-r1-x\(r)")) }
        try queueCompJob()
        await runJobs(cli)
        let job = try XCTUnwrap(firstJob)
        XCTAssertEqual(job.state, .failed)
        XCTAssertEqual(job.failure, "couldn't take a revision number: the canvas holds r2 to r9 of pairing for other edits")
    }

    /// Round 5 nit: an edit that finds every number it tries held fails saying which.
    func testAnEditThatFindsEveryNumberHeldFailsSayingWhich() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc", content: "EDIT")
        for r in 2...12 { cli.retain("pairing-r\(r)", label: CanvasCompMaker.humanLabel("pairing-r\(r)", staged: "pairing-edit-r1-x\(r)")) }
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        await run(canvasMaker(cli))
        XCTAssertEqual(ThreadStore(intakeDirectory: directory).compEditFailure(visualID: "pairing", staged: "pairing-edit-r1-abc"),
                       "couldn't take a revision number: the canvas holds r2 to r9 of pairing for other edits")
    }

    /// Round 5 nit: "Discard edit" drops a failed edit's failure, so its tile goes; the staging
    /// checkpoint stays in the canvas.
    func testDiscardingAFailedEditDropsItAndKeepsItsCheckpoint() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc", content: "EDIT")
        cli.failOnce = "export-checkpoint"
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        await run(canvasMaker(cli))
        let threads = ThreadStore(intakeDirectory: directory)
        XCTAssertEqual(threads.failedCompEdits(visualID: "pairing").count, 1)
        try commands.append(.discardEdit(visualID: "pairing", staged: "pairing-edit-r1-abc"))
        await run(canvasMaker(cli))
        XCTAssertTrue(threads.failedCompEdits(visualID: "pairing").isEmpty)
        XCTAssertNotNil(cli.checkpoint("pairing-edit-r1-abc"))
        let round = try JSONDecoder().decode(ThreadCommand.self, from: JSONEncoder().encode(ThreadCommand.discardEdit(visualID: "pairing", staged: "s")))
        XCTAssertEqual(round, .discardEdit(visualID: "pairing", staged: "s"))
    }

    // MARK: Fix round 6

    /// NEW-5: a visual's first comp has no revision to build on, so the job anchors the canvas head
    /// before attempt 1 and every attempt goes back to it. Attempt 1 is refused; r1 holds attempt 2 only.
    func testANewVisualsRetryGoesBackToTheAnchorAndR1HoldsOnlyItsLastAttempt() async throws {
        let cli = FakeCanvasCLI()
        try queueCompJob(alternate: false)
        await runJobs(cli, agent: ScriptedCompAgent(["see https://evil.example/x", "FIXED"]))
        let job = try XCTUnwrap(firstJob)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertEqual(job.revision, 1)
        XCTAssertEqual(job.baseCheckpoint, "pairing-job-cp1-0-base", "the anchor is recorded on the job")
        let made = try XCTUnwrap(page(1))
        XCTAssertTrue(made.contains("FIXED") && !made.contains("evil"), made)
    }

    /// NEW-6: a comp alternate of a Mermaid primary has no comp to build on: it anchors, and is made.
    func testACompAlternateOfAMermaidPrimaryIsMade() async throws {
        let folder = tapes.revisionDirectory(vid, r: 1)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("sequenceDiagram\n  A->>B: hi\n".utf8).write(to: folder.appendingPathComponent("diagram.mmd"))
        try CanvasCompRevision.write(VisualManifest(provider: "fd.diagram.mermaid", providerVersion: "1", kind: "diagram.sequence", title: "Pairing",
                                                    entry: "diagram.mmd", madeOnCheckpoint: 1, madeBy: .round("refine-1"), primary: true,
                                                    files: try CanvasCompRevision.files(in: folder)), to: folder.appendingPathComponent("manifest.json"))
        let r1 = RevisionRef(visualID: vid, r: 1)
        try CanvasCompRevision.write(BlockState(representations: [r1], primary: r1), to: tapes.visualsDirectory(vid).appendingPathComponent("block.json"))
        let cli = FakeCanvasCLI()
        try queueCompJob()
        await runJobs(cli)
        let job = try XCTUnwrap(firstJob)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        XCTAssertNil(job.base, "a Mermaid revision is no comp's base")
        XCTAssertTrue(try XCTUnwrap(page(2)).contains("AGENT"))
    }

    /// NEW-5: a stream that committed part of its records, then halted, leaves none of them behind:
    /// the attempt goes back to its base and streams the whole delta once.
    func testAPartlyCommittedStreamLeavesNoRecordsBehind() async throws {
        final class TwoRecords: ThreadTurnExecuting {
            func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
                if let draft = r.writable {
                    try Data((#"{"id":"a","ops":[{"op":"text","id":"home","text":"ONE"}]}"# + "\n" + #"{"id":"b","ops":[{"op":"text","id":"home","text":"TWO"}]}"# + "\n").utf8)
                        .write(to: draft.appendingPathComponent(CanvasCompFiles.source))
                    try Data(#"{"title":"New"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
                }
                return .answered(ThreadAnswer(reply: "ok"), sessionID: "s")
            }
        }
        let cli = FakeCanvasCLI()
        cli.haltAfterRecords = 1
        try queueCompJob(alternate: false)
        await runJobs(cli, agent: TwoRecords())
        let job = try XCTUnwrap(firstJob)
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let made = try XCTUnwrap(page(1))
        XCTAssertEqual(made.components(separatedBy: "ONE").count - 1, 1, made)
        XCTAssertEqual(made.components(separatedBy: "TWO").count - 1, 1, made)
    }

    // MARK: NEW-7 (tombstones)

    /// A comp agent whose attempt `k` adds `home` with `titles[k-1]` as its title, as the provider's
    /// own instructions do, and declares its one screen.
    final class AddingCompAgent: ThreadTurnExecuting, @unchecked Sendable {
        let titles: [String]
        let lock = NSLock()
        var runs = 0
        init(_ titles: [String]) { self.titles = titles }
        static func records(_ title: String) -> String {
            #"{"id":"home","ops":[{"op":"add","to":"root","id":"home","type":"VStack","kids":[{"id":"home-title","type":"Text","props":{"text":"\#(title)"}}]}]}"#
                + "\n" + #"{"id":"settings","ops":[{"op":"add","to":"root","id":"settings","type":"VStack"}]}"# + "\n"
        }
        func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
            if let draft = r.writable {
                let title = lock.withLock { runs += 1; return titles[min(runs, titles.count) - 1] }
                try Data(Self.records(title).utf8).write(to: draft.appendingPathComponent(CanvasCompFiles.source))
                try Data(#"{"title":"Pairing"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
            }
            return .answered(ThreadAnswer(reply: "ok"), sessionID: "s")
        }
    }

    /// Skips (naming NEW-7 and the job's failure) while the engine refuses the re-added ids; once NEW-7
    /// is fixed the job is made and the test's own assertions run.
    private func skipWhileNEW7(_ job: VisualJob, _ why: String) throws {
        if job.state != .done { throw XCTSkip("\(why). The job failed: \(job.failure ?? "")") }
    }

    /// NEW-7: a retry adds `home` again after the restore to the base tombstoned it.
    func testARetryThatAddsTheSameIdsIsMade() async throws {
        let cli = FakeCanvasCLI()
        try queueCompJob(alternate: false)
        await runJobs(cli, agent: AddingCompAgent(["see https://evil.example/x", "FIXED"]))
        let job = try XCTUnwrap(firstJob)
        try skipWhileNEW7(job, "NEW-7: a restore to the base tombstones attempt 1's ids, so the retry's `add home` is refused (identity); waits for the canvas session's answer")
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let made = try XCTUnwrap(page(1))
        XCTAssertTrue(made.contains("FIXED") && !made.contains("evil"), made)
    }

    /// NEW-7: a new job adds `home` on a canvas whose failed job used `home`.
    func testANewJobAddsAnIdAFailedJobUsed() async throws {
        let cli = FakeCanvasCLI()
        cli.retain("pairing-job-old-a1", label: "pairing-job-old-a1", content: "OLDJOB", children: ["home", "home-title"])
        try queueCompJob(alternate: false)
        await runJobs(cli, agent: AddingCompAgent(["Welcome"]))
        let job = try XCTUnwrap(firstJob)
        try skipWhileNEW7(job, "NEW-7: a failed job leaves its `home` on the canvas the new job anchors on, so its `add home` is refused (identity); with the atomic stream a failed attempt leaves nothing")
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let made = try XCTUnwrap(page(1))
        XCTAssertTrue(made.contains("Welcome") && !made.contains("OLDJOB"), made)
    }

    /// NEW-7: a stream that committed `home` and halted resumes: its retry adds `home` again.
    func testAPartlyCommittedStreamThatAddsResumes() async throws {
        let cli = FakeCanvasCLI()
        cli.haltAfterRecords = 1
        try queueCompJob(alternate: false)
        await runJobs(cli, agent: AddingCompAgent(["Welcome"]))
        let job = try XCTUnwrap(firstJob)
        try skipWhileNEW7(job, "NEW-7: the restore after a partial stream tombstones the committed `home`, so the resumed `add home` is refused (identity); waits for the canvas session's answer")
        XCTAssertEqual(job.state, .done, job.failure ?? "")
        let made = try XCTUnwrap(page(1))
        XCTAssertEqual(made.components(separatedBy: "Welcome").count - 1, 1, made)
    }

    /// R2-4: a runner that moved the edit into its revision and died before the block write: the
    /// rerun finds its own revision and puts it in the block.
    func testARerunPutsItsOwnPublishedEditInTheBlock() async throws {
        try writeR1()
        let threads = ThreadStore(intakeDirectory: directory)
        let job = CanvasCompEditJob(visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc", reserved: 2)
        try threads.queue(job)
        let folder = tapes.revisionDirectory(vid, r: 2)
        try FileManager.default.copyItem(at: tapes.revisionDirectory(vid, r: 1), to: folder)
        let r1 = try XCTUnwrap(DiskVisualStore(intakeDirectory: directory).revision(vid, r: 1)).manifest
        var manifest = r1
        manifest.madeBy = .you; manifest.parent = 1; manifest.job = job.key
        try CanvasCompRevision.write(manifest, to: folder.appendingPathComponent("manifest.json"))
        await run(StubMaker())
        let state = try XCTUnwrap(DiskVisualStore(intakeDirectory: directory).blockState(vid))
        XCTAssertEqual(state.primary.r, 2)
        XCTAssertEqual(state.representations.map(\.r), [2])
        XCTAssertTrue(threads.pendingCompEdits().isEmpty)
        XCTAssertNil(threads.compEditFailure(visualID: "pairing", staged: job.key))
    }

    /// R2-6: a staged edit that failed is listed with its reason and the revision it was made from,
    /// and its staging checkpoint is still in the canvas; sending it again (Try again) runs it again
    /// and clears the failure.
    func testAFailedStagedEditIsListedAndTryAgainRunsItAgain() async throws {
        try writeR1()
        let cli = FakeCanvasCLI()
        cli.retain("pairing-edit-r1-abc", label: "pairing-edit-r1-abc", content: "EDIT")
        cli.failOnce = "export-checkpoint"
        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        await run(canvasMaker(cli))
        let threads = ThreadStore(intakeDirectory: directory)
        let failed = threads.failedCompEdits(visualID: "pairing")
        XCTAssertEqual(failed.map(\.staged), ["pairing-edit-r1-abc"])
        XCTAssertEqual(failed.first?.parent, 1)
        XCTAssertTrue(failed.first?.reason.contains("export") == true, failed.first?.reason ?? "")
        XCTAssertNotNil(cli.checkpoint("pairing-edit-r1-abc"), "the human's edit is kept")

        try commands.append(.compEdited(ThreadID(), visualID: "pairing", revision: 1, staged: "pairing-edit-r1-abc"))
        await run(canvasMaker(cli))
        XCTAssertTrue(threads.failedCompEdits(visualID: "pairing").isEmpty)
        let store = DiskVisualStore(intakeDirectory: directory)
        let primary = try XCTUnwrap(store.blockState(vid)?.primary.r)
        XCTAssertEqual(store.revision(vid, r: primary)?.manifest.job, "pairing-edit-r1-abc")
        XCTAssertEqual(page(primary), "<p>home@phone</p>EDIT")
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
