import Foundation
import GuideKit
import HostKit

/// What a tab in a guided project is launched with: the variables every guide hook and skill
/// checks before it does anything, and the `fd-guide` command itself.
///
/// Pure, so "a developer tab gets nothing" is one assertion rather than a promise spread over the
/// launch path. `SessionStore` is the one caller.
enum GuideLaunch {
    static let guidedKey = "FD_GUIDED", explainKey = "FD_GUIDE_EXPLAIN", binKey = "FLIGHTDECK_GUIDE_BIN", roleKey = "FD_GUIDE_ROLE"
    static let rootKey = GuideProject.rootKey

    /// The project's `GuideOffMarker`, which the app writes when guided mode is switched off under the tab.
    static let offMarkerKey = GuideOffMarker.key

    /// What a codex thread that is NOT guided is sent when its account's home holds the guide skills
    /// (`SessionStore.guiding`). Its commands run in the account's shared daemon, and a bare `codex`
    /// typed in a guided tab starts that daemon with the tab's whole environment. Every guide skill
    /// and hook counts only the exact value 1, so this one variable overrules the rest, whichever
    /// others a guided tab carries. Never sent otherwise: a developer who has not used guided mode
    /// keeps the thread params they always had.
    static let standDown = [guidedKey: "0"]

    /// Used twice: as the tab's own environment, and as a codex thread's (`CodexAdapter.guideEnvironment`).
    /// Empty for a project that is not guided, so a developer tab's environment is byte-identical to today's.
    ///
    /// `worker` is `Session.isSwarmWorker`. A worker keeps the rails and loses the gates: it has
    /// nobody to answer it, and its `BLOCKED:` line is how the swarm hears that it needs something.
    ///
    /// `root` is the project's folder, where the search for `.guide/` stops. Without it a brief in a
    /// folder above, the home folder say, would govern every project below that folder.
    static func environment(guided: Bool, explainMore: Bool, worker: Bool, guideBinary: URL?, root: String? = nil,
                            offMarker: URL? = nil) -> [String: String] {
        guard guided else { return [:] }
        var environment = [
            guidedKey: "1",
            explainKey: explainMore ? "more" : "normal",
            roleKey: worker ? "worker" : "guide",
        ]
        if let guideBinary { environment[binKey] = guideBinary.path }
        if let root { environment[rootKey] = root }
        if let offMarker { environment[offMarkerKey] = offMarker.path }
        return environment
    }

    /// For a claude tab of a person who said they do not write code: the classic renderer, always, and
    /// no "Try the new fullscreen renderer?" at startup, a question they cannot judge. One variable
    /// does both and writes nothing to their claude settings. Probed on claude 2.1.348 in a profile
    /// that showed the question by itself: shown without it, gone with it.
    static func claudeRenderer(for mode: GuideMode) -> [String: String] {
        mode == .developer ? [:] : ["CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN": "1"]
    }

    /// Whether a tab has the stage beside it: one the person talks in, in a guided project, when they said
    /// they do not write code. A coder sees no change anywhere, in a guided project of theirs either.
    static func hasStage(mode: GuideMode, guided: Bool, worker: Bool) -> Bool { mode != .developer && guided && !worker }

    /// For a claude tab with a stage: no guess at the person's next message in the empty prompt. On the
    /// screen it cannot be told from words they typed, so every key would dim and say to send it.
    static let withoutSuggestions = ["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION": "false"]

    /// What a conversation that starts a project begins with, so the person never faces an empty prompt:
    /// the guide pack's skill for claude, and the same request in words for an agent with no such command.
    static let openingCommand = "/fd:new-project"
    static let openingWords = "I want to start a new project. Use the new-project skill, and begin by asking me what I would like to make."

    /// The commands to link into the tab's shim directory (`RouteShims.install`). The skills run a
    /// bare `fd-guide`, and nothing else puts `Contents/MacOS` on a tab's `PATH`.
    static func tools(guided: Bool, guideBinary: URL?) -> [String: URL] {
        guard guided, let guideBinary else { return [:] }
        return ["fd-guide": guideBinary]
    }

    /// Flags that mean the person already decided how claude asks for permission.
    private static let permissionFlags = ["--permission-mode", "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions"]

    /// Adds the guide pack as a second `--plugin-dir` and runs the tab in `auto` permission mode,
    /// unless the person or project set any permission flag. A guided person cannot judge a
    /// per-command prompt, and the guide's own hooks are the rail; a tab that kept claude's default
    /// would stall on prompts nobody can answer. Unchanged when not guided or not claude.
    static func claudeOptions(_ options: AgentOptions, guided: Bool, guidePack: URL?) -> AgentOptions {
        guard guided, case .claude(var flags) = options else { return options }
        if let guidePack { flags = ClaudePluginLocation.injecting(into: flags, pluginDirectory: guidePack) }
        if !permissionFlags.contains(where: { flags.values[$0] != nil }) {
            flags.values["--permission-mode"] = .value("auto")
        }
        return .claude(flags)
    }

    /// Codex's equivalent of claude's `auto` mode: it asks when its sandbox blocks something, and
    /// its own reviewer answers, so no dialog waits for a person. Not `never`, under which a
    /// blocked `npm install` or `git push` just fails with no way to ask. And no sandbox of ours: an
    /// explicit one makes `CodexControlAccess` drop the grant that lets the tab reach `flightdeck`.
    ///
    /// All or nothing. Once the person or project chose any of the three, all three stay theirs,
    /// because a profile mixed from their choice and ours is one nobody picked. "Chose" means in
    /// Flight Deck's settings: a choice in the user's own codex `config.toml` is not seen here, so
    /// in a guided project this profile overrides it.
    static func codexOptions(_ o: CodexThreadOptions, guided: Bool) -> CodexThreadOptions {
        guard guided, o.approvalPolicy == nil, o.sandbox == nil, o.approvalsReviewer == nil else { return o }
        var options = o
        options.approvalPolicy = codexPolicy
        options.approvalsReviewer = codexReviewer
        return options
    }

    private static let codexPolicy = "on-request", codexReviewer = "auto_review"

    /// `o` without the profile `codexOptions` gave it, for a codex too old to have the reviewer
    /// (`CodexAdapter.approvalsReviewerSupported`). Anything else in `o` is a choice and is kept.
    static func withoutCodexProfile(_ o: CodexThreadOptions) -> CodexThreadOptions {
        guard o.approvalPolicy == codexPolicy, o.approvalsReviewer == codexReviewer, o.sandbox == nil else { return o }
        var options = o
        options.approvalPolicy = nil
        options.approvalsReviewer = nil
        return options
    }

    /// What a guided agent is told when its conversation starts, or nil when the pack carries no
    /// text. Claude gets the same file from the pack's own SessionStart hook.
    ///
    /// A `worker` has its own: the other one sends the agent to interview the person, and a swarm
    /// worker has nobody to interview.
    static func orientationText(guidePack: URL?, worker: Bool = false) -> String? {
        guard let file = guidePack?.appendingPathComponent(orientationPath(worker: worker)),
              let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func orientationPath(worker: Bool) -> String { "context/guided-\(worker ? "worker" : "start").md" }

    /// The file itself, for grok, whose launch command has the shell read it; nil with the text.
    static func orientationFile(guidePack: URL?, worker: Bool = false) -> URL? {
        orientationText(guidePack: guidePack, worker: worker) == nil
            ? nil : guidePack?.appendingPathComponent(orientationPath(worker: worker))
    }

    /// Where to read the guide skills when the agent does not list them, which the orientation then
    /// tells it to run. A person may have deleted the copies from the account's home, and Flight Deck
    /// leaves them deleted; an OpenCode server may be older than the project's guided switch. Claude
    /// loads the pack itself, and a worker runs no guide skill.
    static func skillFiles(guidePack: URL) -> String {
        let names = CodexBundledSkill.guideSet.map(\.name)
        let files = names.map { "`\(GuidePluginLocation.skillFile($0, in: guidePack).path)`" }
        return "If \(names.map { "`\($0)`" }.joined(separator: " or ")) is not in your skill list, read its file and "
            + "follow it: \(files.joined(separator: " or "))."
    }

    /// `skillFiles` with the folder named once, for grok, whose launch line the tty cuts at 1023 bytes
    /// (`GrokAdapter.typed`). With a path for every skill, a third skill took a long folder past it.
    static func skillFolder(guidePack: URL) -> String {
        let names = CodexBundledSkill.guideSet.map { "`\($0.name)`" }.joined(separator: ", ")
        return "If one of the skills \(names) is not in your skill list, read its file and follow it: "
            + "`\(GuidePluginLocation.skillFile("NAME", in: guidePack).path)`, where NAME is the skill."
    }

    /// `orientationText`, and `skillFiles` after it for everyone but a worker.
    static func orientation(guidePack: URL?, worker: Bool) -> String? {
        guard let guidePack, let text = orientationText(guidePack: guidePack, worker: worker) else { return nil }
        return worker ? text : text + "\n\n" + skillFiles(guidePack: guidePack)
    }

    /// `orientation` for an OpenCode session, ending with the command spelled out in full.
    ///
    /// OpenCode runs a session's commands in its server's environment, and one server serves every
    /// tab of the account, so neither the tab's variables nor its `PATH` reach them. A bare
    /// `fd-guide` is not found there, and one found by path would answer `guided: false`, so each
    /// guide skill would stop at its first step. `environment` is the tab's own (`environment(guided:…)`).
    static func openCodeOrientation(guidePack: URL?, environment: [String: String]) -> String? {
        guard let text = orientation(guidePack: guidePack, worker: environment[roleKey] == "worker") else { return nil }
        guard let binary = environment[binKey] else { return text }
        let variables = environment.filter { $0.key != binKey }.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(ShellQuote.word($0.value))" }.joined(separator: " ")
        return """
        \(text)

        Commands in this session do not get the guide's variables. Wherever this text or a guide skill says \
        `fd-guide`, write the variables and the full path in front, as in this command: \
        `\(variables) \(ClaudeSession.shellQuoted(binary)) brief status`
        """
    }

    /// `Contents/MacOS/fd-guide`, beside the CLI. Nil unless it can run, so a bundle built without
    /// it names no binary instead of one every hook would fail to start.
    static func bundledBinary(bundle: Bundle = .main) -> URL? {
        guard let url = bundle.url(forAuxiliaryExecutable: "fd-guide"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }
}
