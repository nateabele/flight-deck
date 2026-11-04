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
    /// Who made the revision when the draft's `visual.json` does not say: `thread`.
    public init(cli: any CanvasCLI, readyAttempts: Int = 40, readyInterval: Duration = .milliseconds(250)) {
        self.cli = cli; self.readyAttempts = readyAttempts; self.readyInterval = readyInterval
    }

    public func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
        guard revision >= 1, VisualID(rawValue: visualID) != nil else { throw CanvasCompError.failed("not a usable visual id or revision") }
        let checkpoint = CanvasCompFiles.checkpointID(visualID: visualID, revision: revision)
        let created = try await json(["create", "--intake", intake.uuidString, "--visual", visualID])
        guard let canvas = created["canvasId"] as? String, let document = created["documentId"] as? String else {
            throw CanvasCompError.failed("the canvas did not say which canvas it made")
        }
        try await waitUntilReady(canvas, state: created["state"] as? String)

        var list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        // A retry after a failure past this point finds its checkpoint already retained: the design is not streamed again.
        if Self.entry(checkpoint, in: list) == nil {
            let source = draft.appendingPathComponent(CanvasCompFiles.source)
            if FileManager.default.fileExists(atPath: source.path) {
                let streamed = try await cli.run(["stream", canvas], stdin: source)
                guard streamed.exitCode == 0 else { throw Self.failure(streamed, doing: "stream the comp") }
                list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
            }
            guard let head = list["revision"] as? String, let branch = list["branchId"] as? String else {
                throw CanvasCompError.failed("the canvas did not report its head revision")
            }
            // The event id names this checkpoint at this head, so a retry is the same command and the engine answers it once.
            let event = "\(checkpoint)-\(Self.shortHash(branch + "|" + head))"
            let create: [String: Any] = ["kind": "checkpoint.create", "eventId": event, "actorId": "producer", "checkpointId": checkpoint,
                                         "scopeId": "root", "expectedRevision": head, "expectedBranchId": branch, "label": checkpoint,
                                         "parentCheckpointId": NSNull(), "capture": NSNull()]
            _ = try await json(["apply", canvas, String(decoding: try JSONSerialization.data(withJSONObject: create, options: [.sortedKeys]), as: UTF8.self)])
            list = try await json(["apply", canvas, #"{"kind":"checkpoint.list"}"#])
        }
        guard let entry = Self.entry(checkpoint, in: list), let branch = entry["branchId"] as? String else {
            throw CanvasCompError.failed("checkpoint \(checkpoint) was not retained")
        }

        let export = draft.appendingPathComponent(CanvasCompFiles.export, isDirectory: true)
        let exported = try await cli.run(["export-checkpoint", canvas, checkpoint, "--out", export.path], stdin: nil)
        guard exported.exitCode == 0 else { throw Self.failure(exported, doing: "export \(checkpoint)") }
        let manifest = try Self.exportManifest(export)
        // The default set, which is `VisualSnapshotPlan`'s: every screen at the default viewport, the default screen at every viewport.
        let snapped = try await cli.run(["snapshot", canvas, checkpoint, "--out", draft.path], stdin: nil)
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

    /// One verb whose reply is a JSON object.
    private func json(_ arguments: [String]) async throws -> [String: Any] {
        let result = try await cli.run(arguments, stdin: nil)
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
