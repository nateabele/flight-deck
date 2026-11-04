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

    public func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
        guard revision >= 1, VisualID(rawValue: visualID) != nil else { throw CanvasCompError.failed("not a usable visual id or revision") }
        let checkpoint = CanvasCompFiles.checkpointID(visualID: visualID, revision: revision)
        let created = try await json(["create", "--intake", intake.uuidString, "--visual", visualID])
        guard let canvas = created["canvasId"] as? String, let document = created["documentId"] as? String else {
            throw CanvasCompError.failed("the canvas did not say which canvas it made")
        }
        try await waitUntilReady(canvas, state: created["state"] as? String)

        // A human's saved edit is already a checkpoint the app made: this path exports it and never creates one.
        let human = Self.author(draft) == "you"
        var list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        if let existing = Self.entry(checkpoint, in: list) {
            // A retry of this same path finds its own checkpoint; one another writer took under this name is not ours.
            guard existing["label"] as? String == (human ? checkpoint : Self.producerLabel(checkpoint)) else {
                throw CanvasCompError.failed("\(checkpoint) is already taken by another edit")
            }
        } else {
            guard !human else { throw CanvasCompError.failed("\(checkpoint) is not a saved edit") }
            // The agent's NDJSON is a delta against the previous revision. The head may have moved off it (an older
            // revision opened in edit mode, an unsaved text edit), so it goes back to that checkpoint first, on a new
            // branch, and nothing newer is lost.
            let parent = CanvasCompFiles.checkpointID(visualID: visualID, revision: revision - 1)
            if revision > 1, let base = Self.entry(parent, in: list),
               base["revision"] as? String != list["revision"] as? String || base["branchId"] as? String != list["branchId"] as? String {
                try await restore(canvas, to: parent, head: list["revision"] as? String ?? "")
                list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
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
            // The event id names this checkpoint at this head, so a retry is the same command and the engine answers it once.
            let event = "\(checkpoint)-\(Self.shortHash(branch + "|" + head))"
            let create: [String: Any] = ["kind": "checkpoint.create", "eventId": event, "actorId": "producer", "checkpointId": checkpoint,
                                         "scopeId": "root", "expectedRevision": head, "expectedBranchId": branch, "label": Self.producerLabel(checkpoint),
                                         "parentCheckpointId": NSNull(), "capture": NSNull()]
            _ = try await json(["apply", canvas, String(decoding: try JSONSerialization.data(withJSONObject: create, options: [.sortedKeys]), as: UTF8.self)])
            list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        }
        guard let entry = Self.entry(checkpoint, in: list), let branch = entry["branchId"] as? String else {
            throw CanvasCompError.failed("checkpoint \(checkpoint) was not retained")
        }

        let export = draft.appendingPathComponent(CanvasCompFiles.export, isDirectory: true)
        // The canvas player makes the comp interactive on the phone (wave 2 stream E). Asked for only when this CLI offers it,
        // so a build without it still exports the static pages.
        let exportArguments = ["export-checkpoint", canvas, checkpoint, "--out", export.path]
        let player = await offersPlayer()
        var exported = try await call(exportArguments + (player ? ["--player"] : []), stdin: nil)
        // A CLI that lists the flag but refuses it still makes the comp: once more without it, static.
        if player, exported.exitCode != 0, Self.refusedPlayerFlag(exported) {
            exported = try await call(exportArguments, stdin: nil)
        }
        guard exported.exitCode == 0 else { throw Self.failure(exported, doing: "export \(checkpoint)") }
        let manifest = try Self.exportManifest(export)
        // The default set, which is `VisualSnapshotPlan`'s: every screen at the default viewport, the default screen at every viewport.
        let snapped = try await call(["snapshot", canvas, checkpoint, "--out", draft.path], stdin: nil)
        guard snapped.exitCode == 0 else { throw Self.failure(snapped, doing: "snapshot \(checkpoint)") }

        let states = Self.defaultFirst(manifest.screens, manifest.defaultScreen)
        let sizes = Self.defaultFirst(manifest.viewports, manifest.defaultViewport)
        let ref = CanvasCompRef(canvasID: canvas, documentID: document, branchID: branch, checkpointID: checkpoint, screens: states,
                                viewports: sizes, createdBy: Self.author(draft), intakeID: intake, visualID: visualID, revision: revision,
                                player: manifest.player.map { CanvasCompFiles.export + "/" + $0 })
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

    /// Brings the head back to `checkpoint` with the engine's own whole-document restore (preview, then apply its plan),
    /// keeping compatible state. The engine puts the result on a new branch, so nothing newer is lost.
    private func restore(_ canvas: String, to checkpoint: String, head: String) async throws {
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
        _ = try await json(["apply", canvas, try encode(["kind": "restore.apply", "request": request, "planHash": plan])])
    }

    /// Whether this `flightdeck` takes `export-checkpoint --player`: the `export-checkpoint` usage line of its `canvas --help`
    /// lists the option. A failed probe is no.
    private func offersPlayer() async -> Bool {
        guard let help = try? await call(["--help"], stdin: nil), help.exitCode == 0 else { return false }
        return Self.helpOffersPlayer(String(decoding: help.stdout, as: UTF8.self))
    }

    /// `--player` (or `[--player]`) as an option token of the usage line that starts with `export-checkpoint`; the flag named
    /// for another verb, or in prose, does not count.
    static func helpOffersPlayer(_ help: String) -> Bool {
        help.split(separator: "\n").contains { line in
            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            return tokens.first == "export-checkpoint" && tokens.contains { $0 == "--player" || $0 == "[--player]" }
        }
    }

    /// The CLI's parser refused `--player` (`flightdeck: canvas export-checkpoint: unexpected flag --player`, or an unknown-flag
    /// wording), as opposed to the export itself failing.
    static func refusedPlayerFlag(_ result: CanvasCLIResult) -> Bool {
        result.stderr.contains("--player") && (result.stderr.contains("unexpected flag") || result.stderr.contains("unknown flag")
                                               || result.stderr.contains("unknown option"))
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
        /// `player.entry`, when the export wrote the player and its page is there.
        var player: String? = nil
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
        // The player is recorded only as the export declares it (`player:{entry,script,document,format}`) and only when its entry
        // is an `.html` page and it and the script are files of the export, so a revision never names a player page it does not carry.
        let declared = object["player"] as? [String: Any]
        let entryName = declared?["entry"] as? String
        let player = entryName?.lowercased().hasSuffix(".html") == true && [entryName, declared?["script"] as? String].allSatisfy { name in
            guard let name, !name.contains("/"), !name.hasPrefix(".") else { return false }
            return FileManager.default.fileExists(atPath: export.appendingPathComponent(name).path)
        } ? entryName : nil
        // A player export also writes `index.html` (the player's own page, named in `player.index`): the phone opens that, so it
        // is the revision's entry. `checkpoint.json`'s `entry` stays the static default page for a reader without the player.
        let index = declared?["index"] as? String
        let opened = player != nil && index == "index.html" && FileManager.default.fileExists(atPath: export.appendingPathComponent("index.html").path)
            ? "index.html" : entry
        return ExportManifest(screens: screens, viewports: viewports, defaultScreen: defaultScreen, defaultViewport: defaultViewport, entry: opened,
                              player: player)
    }

    /// `VisualManifest` reads the first state and size as the defaults.
    static func defaultFirst(_ ids: [String], _ first: String) -> [String] {
        ids.contains(first) ? [first] + ids.filter { $0 != first } : ids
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
