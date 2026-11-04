import Foundation

// `CanvasCompMaking` for ThreadRunner (spec §8 "How this maps onto the canvas plan's Task 10"). ThreadRunner is a detached
// `flightdeck` process; the canvas engine lives in the app's web view. So the comp is made over the app's local control
// socket, through the very `flightdeck canvas …` verbs an agent uses, as the intake's runner (its token is in the
// environment ThreadRunner inherits): create the intake's canvas for the visual, stream the agent's NDJSON, retain
// checkpoint `<visualID>-r<n>`, export it into the draft, and snapshot it. The app closed is a failure the job shows
// ("open Flight Deck to make comps"), never a wait.

/// What one `flightdeck canvas …` run returned.
public struct CanvasCLIResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: String
    public init(exitCode: Int32, stdout: Data, stderr: String) { self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr }
}

/// Runs `flightdeck canvas <arguments>`, with `stdin` (a file) as standard input when given. A protocol so a test drives
/// the maker against a canvas in the test process, through the same arguments.
public protocol CanvasCLI: Sendable {
    func run(_ arguments: [String], stdin: URL?) async throws -> CanvasCLIResult
}

/// The real `flightdeck` binary, the one this process is. `environment` is the runner's own (control socket, runner token).
public struct FlightdeckCanvasCLI: CanvasCLI {
    /// `flightdeck` exits 69 when it cannot reach the app's control socket (`CLIRunner`).
    public static let unreachable: Int32 = 69
    let executable: URL
    let environment: [String: String]
    let runner: CommandRunner
    public init(executable: URL, environment: [String: String], runner: CommandRunner = SystemCommandRunner()) {
        self.executable = executable; self.environment = environment; self.runner = runner
    }
    public func run(_ arguments: [String], stdin: URL?) async throws -> CanvasCLIResult {
        var argv = ["canvas"] + arguments
        var program = executable.path
        if let stdin {
            // `CommandRunner` has no stdin, so a shell redirects it. Every value is a positional argument, never script text.
            argv = ["-c", "f=$1; shift; exec \"$0\" \"$@\" < \"$f\"", executable.path, stdin.path] + argv
            program = "/bin/sh"
        }
        let result = try await runner.run(executable: program, arguments: argv, cwd: FileManager.default.temporaryDirectory,
                                          environment: environment)
        return CanvasCLIResult(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
    }
}

public struct CanvasCompMaker: CanvasCompMaking {
    /// What the visual job shows when the app is closed (spec §8): it fails at once and never waits.
    public static let appAbsent = "open Flight Deck to make comps"
    public static let disabled = "turn Canvas on in Settings → Devices to make comps"
    let cli: any CanvasCLI
    /// A canvas made a moment ago boots offscreen; it is asked again this often, this many times, before the job fails.
    let readyAttempts: Int
    let readyInterval: Duration
    /// The most one `flightdeck canvas` run may take. An app that stops answering fails the job instead of holding
    /// ThreadRunner open; the run is cancelled, which terminates the process.
    let deadline: Duration
    public init(cli: any CanvasCLI, readyAttempts: Int = 40, readyInterval: Duration = .milliseconds(250), deadline: Duration = .seconds(180)) {
        self.cli = cli; self.readyAttempts = readyAttempts; self.readyInterval = readyInterval; self.deadline = deadline
    }

    /// The label an agent's checkpoint carries. A human's saved edit is labelled with its bare checkpoint id
    /// (`CanvasAttachmentModel.save`), so a retained `<visual>-r<n>` says which path made it.
    public static func producerLabel(_ checkpoint: String) -> String { "\(checkpoint) · agent" }
    /// A human's edit retained under its number names the staging checkpoint it was saved as, so a
    /// retry knows its own (R2-1). One saved under its number (before staging) is labelled bare.
    public static func humanLabel(_ checkpoint: String, staged: String?) -> String { staged.map { "\(checkpoint) · \($0)" } ?? checkpoint }

    public func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
        guard revision >= 1, VisualID(rawValue: visualID) != nil else { throw CanvasCompError.failed("not a usable visual id or revision") }
        let checkpoint = CanvasCompFiles.checkpointID(visualID: visualID, revision: revision)
        let created = try await json(["create", "--intake", intake.uuidString, "--visual", visualID])
        guard let canvas = created["canvasId"] as? String, let document = created["documentId"] as? String else {
            throw CanvasCompError.failed("the canvas did not say which canvas it made")
        }
        try await waitUntilReady(canvas, state: created["state"] as? String)

        // A human's saved edit is already a checkpoint the app made: this path retains or exports it, never streams.
        let human = Self.author(draft) == "you"
        let staged = human ? Self.stagedFrom(draft) : nil
        var list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        if let existing = Self.entry(checkpoint, in: list) {
            // A retry of this same path finds its own checkpoint: for a staged edit, one whose label names
            // this edit's staging checkpoint (R2-1). Anything else under the name is another writer's,
            // and a staged edit then takes the next number.
            // and the maker then takes the next number, whoever it is: an edit or an agent's job.
            guard existing["label"] as? String == (human ? Self.humanLabel(checkpoint, staged: staged) : Self.producerLabel(checkpoint)) else {
                throw CanvasCompError.taken(checkpoint)
            }
        } else if let from = staged {
            // A human's edit saved under a staging checkpoint (NEW-1): ThreadRunner gave it revision
            // `revision`, so the canvas goes back to the saved edit and retains it under that number,
            // labelled as the human's. The canvas checkpoint and the revision then agree.
            guard let saved = Self.entry(from, in: list), saved["label"] as? String == from else {
                throw CanvasCompError.failed("\(from) is not a saved edit")
            }
            let base = try await settle(canvas, on: from, saved: saved, list: &list)
            try await create(canvas, checkpoint: checkpoint, actor: "you", label: Self.humanLabel(checkpoint, staged: from), at: base)
            list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        } else {
            guard !human else { throw CanvasCompError.failed("\(checkpoint) is not a saved edit") }
            // The agent's NDJSON is a delta against the previous revision. The head may have moved off it (an older
            // revision opened in edit mode, an unsaved text edit), so it goes back to that checkpoint first, on a new
            // branch, and nothing newer is lost.
            let from = Self.base(draft) ?? revision - 1
            let parent = CanvasCompFiles.checkpointID(visualID: visualID, revision: from)
            if from >= 1, let base = Self.entry(parent, in: list) {
                _ = try await settle(canvas, on: parent, saved: base, list: &list)
            }
            let source = draft.appendingPathComponent(CanvasCompFiles.source)
            if FileManager.default.fileExists(atPath: source.path) {
                let streamed = try await call(["stream", canvas], stdin: source)
                guard streamed.exitCode == 0 else { throw Self.failure(streamed, doing: "stream the comp") }
                list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
            }
            guard let head = list["revision"] as? String, let branch = list["branchId"] as? String else {
                throw CanvasCompError.failed("the canvas did not report its head revision")
            }
            try await create(canvas, checkpoint: checkpoint, actor: "producer", label: Self.producerLabel(checkpoint), at: (head, branch))
            list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        }
        guard let entry = Self.entry(checkpoint, in: list), let branch = entry["branchId"] as? String else {
            throw CanvasCompError.failed("checkpoint \(checkpoint) was not retained")
        }

        let export = draft.appendingPathComponent(CanvasCompFiles.export, isDirectory: true)
        let exported = try await call(["export-checkpoint", canvas, checkpoint, "--out", export.path], stdin: nil)
        guard exported.exitCode == 0 else { throw Self.failure(exported, doing: "export \(checkpoint)") }
        let manifest = try Self.exportManifest(export)
        // The default set, which is `VisualSnapshotPlan`'s: every screen at the default viewport, the default screen at every viewport.
        let snapped = try await call(["snapshot", canvas, checkpoint, "--out", draft.path], stdin: nil)
        guard snapped.exitCode == 0 else { throw Self.failure(snapped, doing: "snapshot \(checkpoint)") }

        let states = Self.defaultFirst(manifest.screens, manifest.defaultScreen)
        let sizes = Self.defaultFirst(manifest.viewports, manifest.defaultViewport)
        let ref = CanvasCompRef(canvasID: canvas, documentID: document, branchID: branch, checkpointID: checkpoint, screens: states,
                                viewports: sizes, createdBy: Self.author(draft), intakeID: intake, visualID: visualID, revision: revision)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(ref).write(to: draft.appendingPathComponent(CanvasCompFiles.ref), options: .atomic)
        return CanvasCompResult(states: states, sizes: sizes, entry: CanvasCompFiles.export + "/" + manifest.entry)
    }

    // MARK: Pieces

    /// One `flightdeck canvas` run, bounded by `deadline`.
    private func call(_ arguments: [String], stdin: URL?) async throws -> CanvasCLIResult {
        let cli = self.cli, deadline = self.deadline
        return try await withThrowingTaskGroup(of: CanvasCLIResult?.self) { group in
            group.addTask { try await cli.run(arguments, stdin: stdin) }
            group.addTask { try await Task.sleep(for: deadline); return nil }
            let first = try await group.next() ?? nil
            group.cancelAll()
            guard let first else { throw CanvasCompError.failed("the canvas did not answer \(arguments.first ?? "canvas") in time") }
            return first
        }
    }

    /// How many times the head is brought back to a checkpoint when something else moved it meanwhile.
    static let settleAttempts = 3

    /// Puts the head on `checkpoint` (its list entry `saved`) and returns that head: as it is when it is
    /// there already, else restored. A head that moved again after the restore (another writer) is
    /// restored again, so what is retained next is never a mix (R2-2). `list` is the latest listing.
    private func settle(_ canvas: String, on checkpoint: String, saved: [String: Any],
                        list: inout [String: Any]) async throws -> (revision: String, branch: String) {
        for _ in 0..<Self.settleAttempts {
            guard let head = list["revision"] as? String, let branch = list["branchId"] as? String else {
                throw CanvasCompError.failed("the canvas did not report its head revision")
            }
            if saved["revision"] as? String == head, saved["branchId"] as? String == branch { return (head, branch) }
            let restored = try await restore(canvas, to: checkpoint, head: head)
            list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
            guard let now = list["revision"] as? String, let nowBranch = list["branchId"] as? String else { continue }
            // The engine answers a restore with the head it made; without one, the next listing is the base.
            if let restored, restored.0 != now || restored.1 != nowBranch { continue }
            return (now, nowBranch)
        }
        throw CanvasCompError.failed("the canvas head kept moving while going back to \(checkpoint)")
    }

    /// Retains `checkpoint` at exactly `base`: the engine refuses it if the head has moved since.
    /// The event id names this checkpoint at this head, so a retry is the same command and the engine answers it once.
    private func create(_ canvas: String, checkpoint: String, actor: String, label: String, at base: (revision: String, branch: String)) async throws {
        let event = "\(checkpoint)-\(Self.shortHash(base.branch + "|" + base.revision))"
        let create: [String: Any] = ["kind": "checkpoint.create", "eventId": event, "actorId": actor, "checkpointId": checkpoint,
                                     "scopeId": "root", "expectedRevision": base.revision, "expectedBranchId": base.branch, "label": label,
                                     "parentCheckpointId": NSNull(), "capture": NSNull()]
        _ = try await json(["apply", canvas, String(decoding: try JSONSerialization.data(withJSONObject: create, options: [.sortedKeys]), as: UTF8.self)])
    }

    /// Brings the head back to `checkpoint` with the engine's own whole-document restore (preview, then apply its plan),
    /// keeping compatible state. The engine puts the result on a new branch, so nothing newer is lost.
    /// Answers the head the restore made, when the engine says.
    private func restore(_ canvas: String, to checkpoint: String, head: String) async throws -> (String, String)? {
        let scope = try await json(["apply", canvas, #"{"kind":"scope.inspect","scopeId":"root"}"#])
        guard let scopeHash = scope["scopeHash"] as? String else { throw CanvasCompError.failed("the canvas did not report its scope") }
        let request: [String: Any] = ["eventId": "restore-\(checkpoint)-\(Self.shortHash(head))", "actorId": "producer", "checkpointId": checkpoint,
                                      "scopeId": "root", "expectedRevision": head, "expectedScopeHash": scopeHash,
                                      "statePolicy": "preserve-compatible", "insertion": NSNull()]
        let encode = { (o: [String: Any]) in String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self) }
        let preview = try await json(["apply", canvas, try encode(["kind": "restore.preview", "request": request])])
        guard let plan = (preview["plan"] as? [String: Any])?["planHash"] as? String else {
            throw CanvasCompError.failed("the canvas could not plan going back to \(checkpoint)")
        }
        let applied = try await json(["apply", canvas, try encode(["kind": "restore.apply", "request": request, "planHash": plan])])
        guard let revision = applied["revision"] as? String, let branch = applied["branchId"] as? String else { return nil }
        return (revision, branch)
    }

    /// One verb whose reply is a JSON object.
    private func json(_ arguments: [String]) async throws -> [String: Any] {
        let result = try await call(arguments, stdin: nil)
        guard result.exitCode == 0 else { throw Self.failure(result, doing: arguments.first ?? "canvas") }
        guard let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw CanvasCompError.failed("canvas \(arguments.first ?? ""): the reply was not JSON")
        }
        return object
    }

    private func waitUntilReady(_ canvas: String, state first: String?) async throws {
        var state = first
        for attempt in 0...readyAttempts {
            switch state {
            case "ready": return
            case "disabled": throw CanvasCompError.canvasDisabled
            case "failed", "stopped": throw CanvasCompError.failed("the canvas engine did not start (\(state ?? ""))")
            default: break
            }
            guard attempt < readyAttempts else { break }
            try await Task.sleep(for: readyInterval)
            state = try await json(["status", canvas])["state"] as? String
        }
        throw CanvasCompError.failed("the canvas engine was not ready in time")
    }

    /// The app's refusal, in the job's words. `flightdeck` prints `flightdeck: <code>: <message>` on stderr.
    static func failure(_ result: CanvasCLIResult, doing what: String) -> CanvasCompError {
        if result.exitCode == FlightdeckCanvasCLI.unreachable { return .appNotRunning }
        if result.stderr.contains("canvas_disabled") { return .canvasDisabled }
        let said = (result.stderr.isEmpty ? String(decoding: result.stdout.suffix(2000), as: UTF8.self) : result.stderr)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed("couldn't \(what): \(said.isEmpty ? "exit \(result.exitCode)" : String(said.suffix(2000)))")
    }

    private static func entry(_ checkpoint: String, in list: [String: Any]) -> [String: Any]? {
        (list["checkpoints"] as? [[String: Any]])?.first { $0["id"] as? String == checkpoint }
    }

    struct ExportManifest {
        var screens: [String], viewports: [String], defaultScreen: String, defaultViewport: String, entry: String
    }
    /// What `export/checkpoint.json` declares. The entry is a page of the export, never a path out of it.
    static func exportManifest(_ export: URL) throws -> ExportManifest {
        guard let data = try? Data(contentsOf: export.appendingPathComponent("checkpoint.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let screens = (object["screens"] as? [[String: Any]])?.compactMap({ $0["id"] as? String }), !screens.isEmpty,
              let viewports = (object["viewports"] as? [[String: Any]])?.compactMap({ $0["id"] as? String }), !viewports.isEmpty,
              let defaultScreen = object["defaultScreen"] as? String, let defaultViewport = object["defaultViewport"] as? String,
              let entry = object["entry"] as? String, !entry.contains("/"), !entry.hasPrefix("."), entry.hasSuffix(".html") else {
            throw CanvasCompError.failed("the export declares no screens and viewports; declare them in the root's props (screens, viewports, defaultScreen, defaultViewport)")
        }
        return ExportManifest(screens: screens, viewports: viewports, defaultScreen: defaultScreen, defaultViewport: defaultViewport, entry: entry)
    }

    /// `VisualManifest` reads the first state and size as the defaults.
    static func defaultFirst(_ ids: [String], _ first: String) -> [String] {
        ids.contains(first) ? [first] + ids.filter { $0 != first } : ids
    }

    /// `visual.json`'s `from`: the staging checkpoint a human's edit was saved under, when its
    /// revision number was given later (NEW-1).
    static func stagedFrom(_ draft: URL) -> String? {
        guard let data = try? Data(contentsOf: draft.appendingPathComponent("visual.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["from"] as? String
    }

    /// `visual.json`'s `base`: the revision an agent's delta goes onto, which ThreadRunner writes.
    static func base(_ draft: URL) -> Int? {
        guard let data = try? Data(contentsOf: draft.appendingPathComponent("visual.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["base"] as? Int
    }

    /// `visual.json`'s `createdBy` (`round` for a round's request), else `thread`.
    static func author(_ draft: URL) -> String {
        guard let data = try? Data(contentsOf: draft.appendingPathComponent("visual.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let by = object["createdBy"] as? String, CanvasCompRef.authors.contains(by) else { return "thread" }
        return by
    }

    static func shortHash(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}
