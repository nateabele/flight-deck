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
    public static let disabled = "Canvas is off in this run, so comps cannot be made"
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

    /// The label an agent's checkpoint carried before attempts were staged (round 5); kept for reading old canvases.
    public static func producerLabel(_ checkpoint: String) -> String { "\(checkpoint) · agent" }
    /// A `<visual>-r<n>` retained from a staging checkpoint (a human's edit, or an agent's validated
    /// attempt) names it, so a retry knows its own (R2-1, R3-1). One saved under its number before
    /// staging is labelled bare.
    public static func humanLabel(_ checkpoint: String, staged: String?) -> String { staged.map { "\(checkpoint) · \($0)" } ?? checkpoint }

    /// A human's saved edit made into revision `revision`: the canvas retains the checkpoint the app
    /// saved under that number (or finds it retained), and it is exported and snapshotted into the
    /// draft. Never streams anything: the edit is already a checkpoint.
    public func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
        guard revision >= 1, VisualID(rawValue: visualID) != nil else { throw CanvasCompError.failed("not a usable visual id or revision") }
        guard Self.author(draft) == "you" else { throw CanvasCompError.failed("an agent's comp is made by attempts (makeAttempt), not here") }
        let checkpoint = CanvasCompFiles.checkpointID(visualID: visualID, revision: revision)
        let (canvas, document) = try await open(intake: intake, visualID: visualID)
        let staged = Self.stagedFrom(draft)
        var list = try await listing(canvas)
        if let existing = Self.entry(checkpoint, in: list) {
            // A retry of this same edit finds its own checkpoint: one whose label names this edit's staging
            // checkpoint (R2-1). Anything else under the name is another writer's: the edit takes the next number.
            guard existing["label"] as? String == Self.humanLabel(checkpoint, staged: staged) else { throw CanvasCompError.taken(checkpoint) }
        } else if let from = staged {
            // Saved under a staging checkpoint (NEW-1): the canvas goes back to the saved edit and retains it
            // under the number ThreadRunner gave it, so the canvas checkpoint and the revision agree.
            guard let saved = Self.entry(from, in: list), saved["label"] as? String == from else {
                throw CanvasCompError.failed("\(from) is not a saved edit")
            }
            let base = try await settle(canvas, on: from, saved: saved, list: &list)
            try await create(canvas, checkpoint: checkpoint, actor: "you", label: Self.humanLabel(checkpoint, staged: from), at: base)
            list = try await listing(canvas)
        } else {
            throw CanvasCompError.failed("\(checkpoint) is not a saved edit")
        }
        return try await finish(canvas, document: document, checkpoint: checkpoint, list: list, author: "you",
                                intake: intake, visualID: visualID, revision: revision, draft: draft)
    }

    /// One agent attempt (R3-1): the agent's NDJSON streamed onto the attempt's base and retained under
    /// its own staging checkpoint, never under `<visual>-r<n>`; exported and snapshotted into the draft
    /// for validation. A rerun of the same attempt (a crash, a re-check) finds its checkpoint and streams
    /// nothing again; a new attempt goes back to the base and streams its new delta.
    ///
    /// The stream names the head it was composed for (R3-3): the first record's `at` is the head the
    /// base was settled to, so a head that moved meanwhile (a human typing in an open editor) refuses it,
    /// and the attempt settles again. Every record id carries the attempt's tag, so a retried delta is
    /// never taken for one already in the journal.
    public func makeAttempt(intake: UUID, attempt: CanvasCompAttempt, draft: URL) async throws -> CanvasCompResult {
        guard VisualID(rawValue: attempt.visualID) != nil else { throw CanvasCompError.failed("not a usable visual id") }
        let (canvas, _) = try await open(intake: intake, visualID: attempt.visualID)
        var list = try await listing(canvas)
        if let existing = Self.entry(attempt.staging, in: list) {
            guard existing["label"] as? String == attempt.staging else { throw CanvasCompError.failed("\(attempt.staging) is another writer's checkpoint") }
        } else {
            let records = try Self.records(draft.appendingPathComponent(CanvasCompFiles.source))
            // The base: the comp revision the agent was shown, or the job's anchor, made the first time and
            // found by every later attempt (NEW-5). Attempt k never builds on attempt k-1.
            if let found = Self.entry(attempt.base, in: list) {
                guard !attempt.anchors || found["label"] as? String == attempt.base else {
                    throw CanvasCompError.failed("\(attempt.base) is another writer's checkpoint")
                }
            } else {
                guard attempt.anchors else { throw CanvasCompError.failed("\(attempt.base), the revision this comp changes, is not in the canvas") }
                // TODO(NEW-7): with the canvas's atomic stream, a failed attempt leaves no nodes and no
                // tombstones, so the canvas a first comp finds is untouched: the anchor is its head as it
                // is. This is where that stream plugs in; until then agents make no comps (`AgentComps`).
                guard let head = list["revision"] as? String, let branch = list["branchId"] as? String else {
                    throw CanvasCompError.failed("the canvas did not report its head revision")
                }
                try await create(canvas, checkpoint: attempt.base, actor: "producer", label: attempt.base, at: (head, branch))
                list = try await listing(canvas)
            }
            var retained = false
            for round in 0..<Self.settleAttempts where !retained {
                guard let entry = Self.entry(attempt.base, in: list) else { throw CanvasCompError.failed("\(attempt.base) is not in the canvas") }
                let base = try await settle(canvas, on: attempt.base, saved: entry, list: &list)
                let tagged = try Self.tag(records, as: "\(attempt.staging)-s\(round)", at: base.revision)
                defer { try? FileManager.default.removeItem(at: tagged) }
                let streamed = try await call(["stream", canvas], stdin: tagged)
                list = try await listing(canvas)
                guard let head = list["revision"] as? String, let branch = list["branchId"] as? String else {
                    throw CanvasCompError.failed("the canvas did not report its head revision")
                }
                // The stream ran whole, and nothing moved the head after its last record: retain exactly that.
                if streamed.exitCode == 0, Self.lastCommitted(streamed.stdout).map({ $0 == head }) ?? true {
                    try await create(canvas, checkpoint: attempt.staging, actor: "producer", label: attempt.staging, at: (head, branch))
                    list = try await listing(canvas)
                    retained = true
                } else if streamed.exitCode != 0, head == base.revision || round == Self.settleAttempts - 1 {
                    // Refused with nothing moved: the delta itself, which the agent is told about.
                    throw Self.failure(streamed, doing: "stream the comp")
                }
            }
            guard retained else { throw CanvasCompError.failed("the canvas head kept moving while the comp was streamed") }
        }
        return try await exportInto(draft, canvas: canvas, checkpoint: attempt.staging)
    }

    /// The validated attempt kept as revision `revision` (R3-1): `<visual>-r<n>` retained at the
    /// attempt's checkpoint, labelled with it, and the draft's export, snapshots and reference made
    /// from `<visual>-r<n>`. A `<visual>-r<n>` another writer holds is `taken`.
    public func keep(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async throws -> CanvasCompResult {
        let checkpoint = CanvasCompFiles.checkpointID(visualID: attempt.visualID, revision: revision)
        let label = Self.humanLabel(checkpoint, staged: attempt.staging)
        let (canvas, document) = try await open(intake: intake, visualID: attempt.visualID)
        var list = try await listing(canvas)
        // A create refused because the head moved meanwhile (a human typing in an open editor) goes back
        // to the attempt and creates again, a bounded number of times; the agent is not run again.
        for round in 0..<Self.settleAttempts {
            if let existing = Self.entry(checkpoint, in: list) {
                guard existing["label"] as? String == label else { throw CanvasCompError.taken(checkpoint) }
                break
            }
            guard let saved = Self.entry(attempt.staging, in: list) else { throw CanvasCompError.failed("\(attempt.staging) is not in the canvas") }
            let base = try await settle(canvas, on: attempt.staging, saved: saved, list: &list)
            do {
                try await create(canvas, checkpoint: checkpoint, actor: "producer", label: label, at: base)
                list = try await listing(canvas)
                break
            } catch {
                list = try await listing(canvas)
                if round == Self.settleAttempts - 1, Self.entry(checkpoint, in: list) == nil { throw error }
            }
        }
        VisualDraft.clearCanvasOutput(draft)
        return try await finish(canvas, document: document, checkpoint: checkpoint, list: list, author: attempt.author,
                                intake: intake, visualID: attempt.visualID, revision: revision, draft: draft)
    }

    // MARK: Pieces

    /// The intake's canvas for the visual, made or found, once it is ready.
    private func open(intake: UUID, visualID: String) async throws -> (canvas: String, document: String) {
        let created = try await json(["create", "--intake", intake.uuidString, "--visual", visualID])
        guard let canvas = created["canvasId"] as? String, let document = created["documentId"] as? String else {
            throw CanvasCompError.failed("the canvas did not say which canvas it made")
        }
        try await waitUntilReady(canvas, state: created["state"] as? String)
        return (canvas, document)
    }

    private func listing(_ canvas: String) async throws -> [String: Any] { try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#]) }

    /// `checkpoint`'s export and snapshots in the draft.
    private func exportInto(_ draft: URL, canvas: String, checkpoint: String) async throws -> CanvasCompResult {
        let export = draft.appendingPathComponent(CanvasCompFiles.export, isDirectory: true)
        try? FileManager.default.removeItem(at: export)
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
        return CanvasCompResult(states: Self.defaultFirst(manifest.screens, manifest.defaultScreen),
                                sizes: Self.defaultFirst(manifest.viewports, manifest.defaultViewport),
                                entry: CanvasCompFiles.export + "/" + manifest.entry)
    }

    /// The player page the export in `draft` records (`export/player.html`), when it has one.
    private static func player(in draft: URL) -> String? {
        (try? exportManifest(draft.appendingPathComponent(CanvasCompFiles.export, isDirectory: true)))?.player.map { CanvasCompFiles.export + "/" + $0 }
    }

    /// The revision's export, snapshots and `canvas.ref.json`, from its retained checkpoint.
    private func finish(_ canvas: String, document: String, checkpoint: String, list: [String: Any], author: String,
                        intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
        guard let entry = Self.entry(checkpoint, in: list), let branch = entry["branchId"] as? String else {
            throw CanvasCompError.failed("checkpoint \(checkpoint) was not retained")
        }
        let result = try await exportInto(draft, canvas: canvas, checkpoint: checkpoint)
        let ref = CanvasCompRef(canvasID: canvas, documentID: document, branchID: branch, checkpointID: checkpoint, screens: result.states,
                                viewports: result.sizes, createdBy: author, intakeID: intake, visualID: visualID, revision: revision,
                                player: Self.player(in: draft))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(ref).write(to: draft.appendingPathComponent(CanvasCompFiles.ref), options: .atomic)
        return result
    }

    /// The agent's NDJSON as compact records (`{id, ops, …}`), the only lines an agent's comp may hold:
    /// a raw engine command could retain or restore checkpoints itself.
    static func records(_ source: URL) throws -> [[String: Any]] {
        guard let text = try? String(contentsOf: source, encoding: .utf8) else {
            throw CanvasCompError.failed("\(CanvasCompFiles.source) is missing; write the comp's records there")
        }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { throw CanvasCompError.failed("\(CanvasCompFiles.source) holds no records") }
        return try lines.enumerated().map { i, line in
            guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  record["id"] is String, record["ops"] is [Any] else {
                throw CanvasCompError.failed("line \(i + 1) of \(CanvasCompFiles.source) is not a record {\"id\", \"ops\"}")
            }
            return record
        }
    }

    /// The records as streamed: each id prefixed with `tag`, the first naming its base `at`, the rest
    /// following it. Written to a file of their own; the draft's source is left as the agent wrote it.
    static func tag(_ records: [[String: Any]], as tag: String, at base: String) throws -> URL {
        var lines: [String] = []
        for (i, var record) in records.enumerated() {
            record["id"] = "\(tag)-\(record["id"] as? String ?? "")"
            record["at"] = i == 0 ? base : nil
            lines.append(String(decoding: try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), as: UTF8.self))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fd-comp-\(UUID().uuidString).ndjson")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    /// The revision the stream's last committed record made, from its result lines; nil when none says.
    static func lastCommitted(_ stdout: Data) -> String? {
        String(decoding: stdout, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["status"] as? String == "committed" else { return nil }
            return object["revision"] as? String
        }.last
    }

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
        var said = (result.stderr.isEmpty ? String(decoding: result.stdout.suffix(2000), as: UTF8.self) : result.stderr)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A stream says why each record was refused on its result lines, not on stderr.
        let why = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  ["refused", "rejected"].contains(object["status"] as? String ?? "") else { return nil }
            return "\(object["code"] as? String ?? "?"): \(object["message"] as? String ?? "")"
        }
        if !result.stderr.isEmpty, !why.isEmpty { said += " (" + why.joined(separator: "; ") + ")" }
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

    /// `visual.json`'s `from`: the staging checkpoint a human's edit was saved under, when its
    /// revision number was given later (NEW-1).
    static func stagedFrom(_ draft: URL) -> String? {
        guard let data = try? Data(contentsOf: draft.appendingPathComponent("visual.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["from"] as? String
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
