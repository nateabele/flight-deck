import Foundation

/// Whether a headless run is read-only (triage, review, drafting — every seat but the integrator)
/// or may write inside its own work dir. Defaults to `.readOnly` on `HeadlessRequest` so every
/// existing caller keeps producing byte-identical argv.
public enum HeadlessAccess: Sendable, Equatable {
    case readOnly
    case writeInWork(URL)
    /// An ask-thread turn (planning v2 R1, D5): it may interrogate the repo with the reading
    /// commands in `HeadlessCommand.threadReadCommands` as well as read files, and writes
    /// nothing. A separate case rather than a change to `.readOnly`, so every round seat keeps
    /// the argv it was probed with. Each adapter gets what it can actually enforce: claude an
    /// allow-list of command patterns, codex and gemini their existing read-only sandboxes
    /// (whose shells already run reads only), grok and opencode the file tools alone.
    case threadRead
    /// A thread turn that makes a visual (planning v2 §5, §9): `.threadRead`, plus Write and Edit
    /// confined to this one draft folder and nowhere else. Only the adapters that can scope a
    /// write by path get it (`HeadlessCommand.threadConfinesWrites`); `build` refuses the rest
    /// with `writesNotConfinable`, never a looser grant. Read access is exactly `.threadRead`'s.
    case threadWrite(URL)
}

public struct HeadlessRequest: Sendable {
    public var agent: AgentID, model: String, effort: String
    public var cwd: URL, readableDirs: [URL], prompt: String
    public var schemaFile: URL, schemaJSON: String, resumeSessionID: String?
    public var access: HeadlessAccess
    /// The account this run bills (grok/gemini spec §3.0). nil is the built-in account — the
    /// CLI's own default home — so argv and environment are exactly what they were before
    /// accounts reached planning. A non-nil account is bound by the profile's
    /// `environment(base:account:)` (via `HeadlessCommand.environment`) and, for codex, picks
    /// which `config.toml` `service_tier` is carried over from (`build`).
    public var account: AgentAccountRef?
    /// Folders the agent's sandbox lets it write besides its own scratch (`AgentSandboxPolicy`):
    /// a thread drafting a visual passes the draft's folder. The integrator's work dir comes
    /// from `access` and need not be listed. No argv changes with it: the sandbox is the boundary.
    public var writable: [URL]
    /// Single files the agent may read besides `readableDirs` (the files an intake's request names
    /// outside its project, `NamedPaths`). The sandbox and the mounts grant exactly the file; an
    /// agent's own directory flag can only name a folder, so it gets the file's parent
    /// (`addDirectories`), which the sandbox still keeps to the one file.
    public var readableFiles: [URL]
    /// The folders among `readableDirs` that the intake's request named (`NamedPaths.split`):
    /// they stay in `readableDirs` for the agent's own directory flag, and are listed here so
    /// the runtimes judge only them by the deny list (`AgentSandboxPolicy.namedFolders`).
    public var namedFolders: [URL]
    public init(agent: AgentID, model: String, effort: String, cwd: URL, readableDirs: [URL],
                prompt: String, schemaFile: URL, schemaJSON: String, resumeSessionID: String?,
                access: HeadlessAccess = .readOnly, account: AgentAccountRef? = nil, writable: [URL] = [],
                readableFiles: [URL] = [], namedFolders: [URL] = []) {
        self.readableFiles = readableFiles; self.namedFolders = namedFolders
        self.agent = agent; self.model = model; self.effort = effort; self.cwd = cwd
        self.readableDirs = readableDirs; self.prompt = prompt; self.schemaFile = schemaFile
        self.schemaJSON = schemaJSON; self.resumeSessionID = resumeSessionID; self.access = access
        self.account = account; self.writable = writable
    }

    /// The folders an agent's `--add-dir` is given: `readableDirs`, and the parent of each readable file.
    public var addDirectories: [URL] {
        var seen = Set<String>()
        return (readableDirs + readableFiles.map { $0.deletingLastPathComponent() }).filter { seen.insert($0.path).inserted }
    }
}

public enum HeadlessCommand {
    /// Read-only tool set for triage under `claude -p`: file reading plus `br` READ verbs. FD is
    /// the only `br` writer (spec §5) — no `br create/update/dep` here. `bv` is deliberately
    /// NOT on this list, for any claude seat: even `Bash(bv --db <path> *)`, scoped to one
    /// round's shadow, is still a prefix match against the WHOLE command line, so it would also
    /// match `bv`'s write/mutating flags on that same invocation (`--export*`, `--update --yes`,
    /// `--rollback`, `--save-baseline`, …). FD runs `bv` itself instead and hands the agent the
    /// resulting files — see `ShadowAnalytics` in RoundPrompts.swift.
    public static let claudeReadOnlyTools =
        "Read Grep Glob Bash(br list *) Bash(br show *) Bash(br graph *) Bash(br ready *)"

    /// Every `br` write verb, denied by name. `--allowedTools` only ADDS allow rules on top of
    /// the user's and project's settings, so a project `.claude/settings.json` allowing
    /// `Bash(br:*)` would still let triage write; deny rules beat allow rules wherever they
    /// come from, so this is what actually holds FD to being the only writer.
    public static let claudeDeniedTools = ["create", "update", "close", "reopen", "delete", "dep", "label",
                                           "comments", "sync", "defer", "undefer", "q", "init"]
        .map { "Bash(br \($0) *)" }.joined(separator: " ")

    /// The integrator's tool set: it merges triage output into files inside its own work dir, so
    /// it needs to write there — unlike every read-only seat, which only ever reads/greps/`br`s.
    public static let claudeWriteTools = "Read Edit Write"

    /// Non-edit tools denied in write mode, on top of `--strict-mcp-config` (below): granting
    /// exactly Read/Edit/Write via `--allowedTools` above is not a sandbox by itself, because
    /// `--allowedTools` only ADDS to whatever the operator's own settings.json already allows —
    /// and this machine's has standing allows like `Bash(git add *)` and `Bash(rg:*)` that
    /// `acceptEdits` would still run unprompted. A bare `Bash` deny beats every one of those
    /// allows regardless of where they came from, which is what actually confines the integrator
    /// to Read/Edit/Write; WebFetch/WebSearch/Task/NotebookEdit are denied the same way as
    /// defense in depth for the same reason, since none of them are edits either.
    public static let claudeWriteDeniedTools = "Bash WebFetch WebSearch Task NotebookEdit"

    /// The built-in tools a read-only seat is given at all. `--restricted` (below) removes
    /// Bash unless `--tools` names it, and every `br` read verb in `claudeReadOnlyTools` is a
    /// Bash rule — so without Bash here the seat could not read the graph. Naming Bash only
    /// makes it AVAILABLE: under `dontAsk`, anything the allow list above doesn't match is
    /// still denied. Probed live on claude 2.1.283, 2026-09-27: the init event lists exactly
    /// these four tools.
    public static let claudeReadOnlyBuiltins = "Read Grep Glob Bash"

    /// Appended to EVERY headless claude run, read-only and write alike. `--allowedTools` and
    /// the denies above only ADD rules on top of whatever settings files load, so under
    /// `dontAsk` a read-only reviewer would inherit standing allows like `Bash(git add *)` — a
    /// "read-only" seat that can stage files. `--restricted` ignores the user, project AND
    /// local settings files (the earlier `--setting-sources local` still loaded the project's
    /// `settings.local.json`), confines the file tools to the working directories plus
    /// `--add-dir`, and refuses `bypassPermissions`. Probed live on claude 2.1.283,
    /// 2026-09-27: a restricted run still authenticates, since login lives in the keychain —
    /// but the settings' `env` block (this machine's `ANTHROPIC_BASE_URL` proxy) is dropped
    /// with the file, so every caller builds the child's environment with
    /// `environment(for:base:home:)`, which re-applies it.
    /// `--strict-mcp-config` with no `--mcp-config` drops every MCP server rather than guessing
    /// whether an `mcp__*` glob is valid `--disallowedTools` syntax.
    public static let claudeIsolation = ["--restricted", "--strict-mcp-config"]

    /// Every headless claude run streams its events as JSONL, so a seat shows what it is doing
    /// while it works — `--output-format json` is silent until the very end. `-p` refuses
    /// stream-json without `--verbose`. Probed live on claude 2.1.283, 2026-09-27, with
    /// `--json-schema` and the isolation flags above, fresh and `--resume`: the stream ends in
    /// the same `result` object `json` printed alone, `structured_output` included (see
    /// `HeadlessOutput.parse`).
    public static let claudeStreaming = ["--output-format", "stream-json", "--verbose"]

    /// Prepended to EVERY codex run, fresh, resumed and write alike. `-s` only sandboxes the
    /// shell commands the model runs; `~/.codex/config.toml` also starts MCP servers (quillmap,
    /// whose file mutators write anywhere) and `~/.codex/hooks.json` hooks, and both run
    /// OUTSIDE that sandbox — a read-only drafter that could still edit the user's repo.
    /// `--ignore-user-config` skips config.toml (auth still comes from `CODEX_HOME`),
    /// `--ignore-rules` skips execpolicy `.rules` allows, and `--disable hooks` turns the
    /// hooks feature off, since hooks.json is read from `CODEX_HOME` whether or not the config
    /// that enabled it loads. Probed live on codex-cli 0.157.1, 2026-09-27: such a run still
    /// authenticates and answers; this machine's config sets no `model_provider`/`base_url`
    /// that would need carrying over with `-c`. Every seat passes `-m` and effort explicitly,
    /// so losing the config's model defaults changes nothing a round depends on. The one
    /// setting that IS carried over is `service_tier` (`CodexUserConfig`), which `build`
    /// appends right after these.
    ///
    /// `model_reasoning_summary=detailed` is not isolation but has to ride with it: without the
    /// user config codex emits NO `reasoning` items at all, so every seat's live headline
    /// (`ActivityParser`) would stay blank. Probed on 0.157.1, 2026-09-27, at medium effort: the
    /// same prompt produced zero reasoning items without it and a `**Planning file inspection
    /// using built-ins**` summary with it.
    public static let codexIsolation = ["--ignore-user-config", "--ignore-rules", "--disable", "hooks",
                                        "-c", "model_reasoning_summary=detailed"]

    /// Write mode's workspace-write sandbox, narrowed to the work dir alone. By default codex
    /// also makes `$TMPDIR` and `/tmp` writable — shared scratch another process (or a later
    /// round) reads — and would add any configured `writable_roots`. Key names verified
    /// against the codex-cli 0.157.1 binary's config schema.
    public static let codexWriteSandbox = ["-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true",
                                           "-c", "sandbox_workspace_write.exclude_slash_tmp=true",
                                           "-c", "sandbox_workspace_write.writable_roots=[]"]

    // MARK: ask-thread reads (R1)

    /// The commands a thread turn may run, as command prefixes (R1). Each one reads: search,
    /// history, listing, and file contents. Patterns are built from these per adapter, so the
    /// claude rules and the opencode patterns can't drift apart.
    public static let threadReadCommands = ["rg", "git log", "git show", "git diff", "git blame", "git grep",
                                            "ls", "cat", "head", "wc", "find"]

    /// The flags that make an allowed reading command write or run something else, and a
    /// redirect after any of them, as claude deny rules, which beat any allow.
    public static let threadDeniedPatterns: [String] =
        threadReadCommands.map { "\($0) *>*" }
        + ["find *-delete*", "find *-exec*", "find *-ok*", "find *-fprint*", "find *-fls*"]
        + ["git diff *--output*", "git log *--output*", "git show *--output*"]
        + ["git grep *-O*", "git grep *--open-files-in-pager*"]
        + ["rg *--pre*"]

    /// Claude's thread tools: the file tools plus each read command, bare and with arguments.
    public static let claudeThreadReadTools = (["Read", "Grep", "Glob"]
        + threadReadCommands.flatMap { ["Bash(\($0))", "Bash(\($0) *)"] }).joined(separator: " ")

    /// The `br` write denies every claude seat carries, plus the writing flags above.
    public static let claudeThreadDeniedTools = ([claudeDeniedTools]
        + threadDeniedPatterns.map { "Bash(\($0))" }).joined(separator: " ")

    /// Whether a thread turn on `agent` can only read files, never run a reading command — the
    /// thread header says "reads files only" for it. No agent, since wave 2 stream C: every
    /// thread agent runs inside `AgentSandbox`, which refuses reads outside the repo and the
    /// workspace and every write outside its scratch, so grok and OpenCode got the shell R1
    /// withheld (their shells could not be confined by pattern; the sandbox confines them by path).
    public static func threadReadsFilesOnly(_ agent: AgentID) -> Bool { false }

    /// Whether a thread turn on `agent` can be given Write confined to one folder by path
    /// (`HeadlessAccess.threadWrite`, spec §5): claude by an absolute-path `Edit`/`Write` allow
    /// rule under `dontAsk`, which denies every write no rule allows. Grok's `Edit(<dir>/**)` allow
    /// was only ever seen holding with the cwd the folder it may write, so a cwd auto-approval
    /// could not be told apart from the rule (review A1-1); it is off until a live `write.scoped`
    /// probe shows it. Codex's and gemini's writable sandboxes are rooted at the working
    /// directory, which for a thread is the user's repo, and OpenCode's edit rule is unprobed
    /// outside a work dir — so those make no visuals ("this agent can't make visuals").
    public static func threadConfinesWrites(_ agent: AgentID) -> Bool { agent == .claude }

    /// Claude's allow rules for a draft folder. `//` makes the path absolute in claude's rule
    /// grammar; a single `/` would be relative to a settings file, and match nothing here.
    /// Both the path as given and its resolved form when they differ (A1-12): a support folder
    /// on a linked volume would otherwise match no rule, and every write would fail closed.
    public static func claudeDraftWriteRules(_ draft: URL) -> [String] {
        let path = draft.standardizedFileURL.path
        var paths = [path]
        if let resolved = realpath(path, nil) {
            let real = String(cString: resolved)
            free(resolved)
            if real != path { paths.append(real) }
        }
        return paths.flatMap { ["Write(/\($0)/**)", "Edit(/\($0)/**)"] }
    }

    /// `-p <prompt> --model <m>` and `--effort <e>` when an effort is set (A1-5): claude refuses
    /// `--effort ""`, and a model with no effort setting (Haiku) has none to give.
    static func claudeHead(_ r: HeadlessRequest) -> [String] {
        ["-p", r.prompt, "--model", r.model] + (r.effort.isEmpty ? [] : ["--effort", r.effort])
    }

    /// Whether a headless run of `agent` can open a PNG with its read tool (spec §11, `image.read`):
    /// claude's Read renders images. The other four are unverified headless, so a round gives
    /// them a visual's source only, and its record says so.
    public static func readsImages(_ agent: AgentID) -> Bool { agent == .claude }

    // MARK: grok (grok 1.0.30, 2026-10-07 — see GrokProfile for where each fact came from)

    /// grok has no single read-only switch, and `--permission-mode plan` is "accepted for
    /// compatibility" only — headless it enforces nothing. A read-only seat is therefore built
    /// from four independent layers, any one of which would hold alone against the common case:
    /// - `--tools` makes these the ONLY built-in tools that exist (no shell, no edit tool);
    /// - `--deny` rules beat every allow from every source, including the operator's
    ///   `~/.claude/settings.json` permissions, which grok also reads;
    /// - `--permission-mode dontAsk` auto-denies anything not pre-approved instead of
    ///   prompting nobody — and overrides a `bypassPermissions` default from those settings;
    /// - `--disallowed-tools Agent` / `--no-subagents` stop a subagent being spawned with a
    ///   tool set of its own.
    /// These three tools are on grok's own "never prompts" read-only list, so `dontAsk` lets
    /// them run without an allow rule.
    public static let grokReadOnlyTools = "read_file,grep,list_dir"

    /// A thread turn's: the read-only tools plus grok's shell, `run_terminal_cmd` (`Bash` in its
    /// rule vocabulary), allowed by `grokThreadDeniedRules` leaving Bash out. Probed on grok
    /// 1.0.30, 2026-11-03, inside `AgentSandbox`: `head -1 AGENTS.md` ran, `cat ~/.ssh/config`
    /// was refused "Operation not permitted", and a `touch` in the repo was refused by grok's
    /// own edit rule before the sandbox had to.
    public static let grokThreadTools = "read_file,grep,list_dir,run_terminal_cmd"
    public static let grokThreadDeniedRules = ["Edit", "Write", "WebFetch", "WebSearch", "MCPTool"] + grokMetadataReadRules

    /// Deny rules for every tool class that writes, executes or leaves the machine. Tool-class
    /// names are grok's rule vocabulary (`Edit` and `Write` are one class, both named so a
    /// rename of either can't reopen it); `MCPTool` with no pattern matches every MCP tool,
    /// so an MCP server that slipped past the isolation environment still can't be called.
    public static let grokDeniedRules = ["Edit", "Write", "Bash", "WebFetch", "WebSearch", "MCPTool"] + grokMetadataReadRules

    /// Read denies for repository metadata, on every grok seat. The first live round's grok
    /// reviewer spent 8 of its 26 tool calls reading `.git` (config, `info/exclude`) and the
    /// beads DB's metadata — nothing a plan review can use, and context every later turn
    /// re-sends. The graph reaches a seat as the file FD writes, never through `.beads`.
    /// `Read(<glob>)` is grok's path rule; it covers `read_file`, `grep` and `list_dir` (probed
    /// on grok 1.0.30, 2026-10-07: a read of `.git/HEAD` came back "Denied by permission policy").
    public static let grokMetadataReadRules = ["Read(**/.git/**)", "Read(**/.beads/**)"]

    /// Re-review C-2, open item 2: grok's own `read_file` read a decoy planted in `GROK_HOME`,
    /// where its login lives (measured on grok 1.0.30, 2026-11-04), and the agent sandbox cannot
    /// tell that read from grok's startup read. So every grok launch denies its file tools that
    /// folder, by absolute path (measured: `Read(/abs/**)` and `Read(**/.grok/**)` refuse the
    /// decoy; `Read(~/**)` does not), computed as `GrokProfile.environment` does: the account's
    /// home, else `<home>/.grok`.
    public static func grokLoginReadRules(_ r: HeadlessRequest, home: URL) -> [String] {
        let grokHome = r.account?.home.path ?? home.appendingPathComponent(".grok").path
        return ["Read(**/.grok/**)", "Read(\(grokHome)/**)"]
    }

    /// The flags every grok seat gets. `streaming-messages-json` is the Anthropic stream shape:
    /// tool use streams as it happens (the seat's live row), and the final `result` line carries
    /// the answer, `structured_output`, `session_id` and usage. `--no-plan` keeps the
    /// interactive plan-mode tools (which write a plan file) out of a headless run.
    public static let grokCommon = ["--output-format", "streaming-messages-json", "--disable-web-search",
                                    "--no-subagents", "--no-plan", "--disallowed-tools", "Agent"]

    /// The integrator's built-in tools: read, plus the two edit tools (`search_replace` edits,
    /// `write` creates). Still no shell.
    public static let grokWriteTools = "read_file,grep,list_dir,search_replace,write"

    /// Denied in write mode — `Edit`/`Write` are absent because the integrator needs them; they
    /// are instead allowed ONLY under its work dir (`Edit(<dir>/**)`), and `dontAsk` denies an
    /// edit anywhere else rather than asking.
    public static let grokWriteDeniedRules = ["Bash", "WebFetch", "WebSearch", "MCPTool"] + grokMetadataReadRules

    /// A new conversation's id. grok's `--session-id` must be a valid UUID that names no
    /// existing session; minting it here (rather than letting grok pick one) means a seat's id
    /// is known before the child even starts. The stream also reports it, and that reported id
    /// is what `HeadlessOutput.parse` returns — the minted one only ever goes TO grok.
    static func mintGrokSessionID() -> String { UUID().uuidString.lowercased() }

    /// The pure check behind `build`'s write-mode `precondition` — a request that fails this
    /// would sandbox the integrator somewhere other than its own work dir, or let it resume
    /// (the integrator always starts fresh), so `build` must never construct argv for it.
    /// Exposed separately so tests can exercise the failure without tripping the trap.
    public enum HeadlessCommandError: Error, Equatable, Sendable {
        case cwdNotWorkDir
        case resumeNotSupportedForWrite
        /// `build` has no arm for this agent yet (grok/gemini until Tracks G/M land). Thrown,
        /// never approximated: a guessed argv for a CLI nobody has probed could run a "read-only"
        /// seat with write tools, which is worse than a round that pauses saying why.
        case agentNotImplemented(AgentID)
        /// The model is not one of this agent's own models (a Claude model on `agy`).
        case modelOutsideFamily(agent: AgentID, model: String)
        /// `.threadWrite` on an adapter that can't confine a write to one folder by path.
        case writesNotConfinable(AgentID)
    }

    public static func validate(_ r: HeadlessRequest) -> HeadlessCommandError? {
        guard case .writeInWork(let dir) = r.access else { return nil }
        if r.cwd != dir { return .cwdNotWorkDir }
        if r.resumeSessionID != nil { return .resumeNotSupportedForWrite }
        return nil
    }

    /// `home` is where `CodexUserConfig` reads the built-in account's `service_tier` from —
    /// injectable so a test never reads the operator's own config. A bound `r.account` reads
    /// its own home's instead (`CodexProfile.serviceTierArguments`). It is also where a
    /// read-only Gemini seat's `GeminiPlanningProject` is written, the one side effect here.
    public static func build(_ request: HeadlessRequest, home: URL = FileManager.default.homeDirectoryForCurrentUser)
        throws(HeadlessCommandError) -> (executable: String, arguments: [String], unsetEnvironment: [String]) {
        // No CLI takes `auto`: a seat on Auto runs its agent's top model. A round resolves its
        // seats before it gets here (`RoundExecutor.run`); this catches every other caller that
        // runs a seat's choice (threads, visuals, re-estimates).
        let r = AutoModel.resolvingAuto(request)
        if case .writeInWork = r.access {
            precondition(validate(r) == nil, "HeadlessCommand.build: invalid write-mode request: \(String(describing: validate(r)))")
        }
        if case .threadWrite = r.access, !threadConfinesWrites(r.agent) { throw .writesNotConfinable(r.agent) }
        switch r.agent {
        case .codex:
            let effort = ["-m", r.model, "-c", "model_reasoning_effort=\(r.effort)"] + codexIsolation
                + CodexProfile(userHome: home).serviceTierArguments(account: r.account)
            let tail = ["--skip-git-repo-check", "--output-schema", r.schemaFile.path]
            if let s = r.resumeSessionID {
                // `exec resume` has no -s flag, and IGNORES the session's recorded model unless
                // -m is passed again (observed 2026-09-26: luna → terra). Pin both.
                return ("codex", ["exec", "resume", "--json"] + effort + ["-c", "sandbox_mode=\"read-only\""] + tail + [s, r.prompt], [])
            }
            let sandbox: [String]
            switch r.access {
            // A thread turn's reads are the read-only sandbox's: its shell runs any reading
            // command, and the sandbox refuses every write.
            case .readOnly, .threadRead, .threadWrite: sandbox = ["-s", "read-only"]
            case .writeInWork: sandbox = ["-s", "workspace-write"] + codexWriteSandbox
            }
            return ("codex", ["exec", "--json"] + effort + sandbox + tail + [r.prompt], [])
        case .claude:
            // `--permission-mode dontAsk`: a user `defaultMode: bypassPermissions` would
            // otherwise skip every check, allow list included. `dontAsk` denies anything not
            // pre-approved rather than prompting — there is nobody to answer a prompt under
            // `-p`. (`default` is not a choice in claude 2.1.283's `--help`: acceptEdits,
            // auto, bypassPermissions, manual, dontAsk, plan.)
            var args: [String]
            switch r.access {
            case .readOnly:
                args = claudeHead(r) + claudeStreaming + [
                        "--json-schema", r.schemaJSON, "--permission-mode", "dontAsk",
                        "--tools", claudeReadOnlyBuiltins, "--allowedTools", claudeReadOnlyTools, "--disallowedTools", claudeDeniedTools]
                for d in r.addDirectories { args += ["--add-dir", d.path] }
            case .threadRead:
                // The read-only seat's shape, with the read commands allowed instead of `br`'s:
                // a thread reads the graph from its workspace, and the repo through git and rg.
                // `--add-dir` is safe here as it is for a reviewer: no edit tool exists to use it.
                args = claudeHead(r) + claudeStreaming + [
                        "--json-schema", r.schemaJSON, "--permission-mode", "dontAsk",
                        "--tools", claudeReadOnlyBuiltins, "--allowedTools", claudeThreadReadTools,
                        "--disallowedTools", claudeThreadDeniedTools]
                for d in r.addDirectories { args += ["--add-dir", d.path] }
            case .threadWrite(let draft):
                // `.threadRead` with the two file-writing tools made to exist, and allowed only
                // under the draft. `dontAsk` denies every write no rule allows, the repo's
                // included, so `--add-dir` (needed for `--restricted` to let the tools reach the
                // draft at all) widens nothing: the allow rules are the boundary.
                args = claudeHead(r) + claudeStreaming + [
                        "--json-schema", r.schemaJSON, "--permission-mode", "dontAsk",
                        "--tools", claudeReadOnlyBuiltins + " Write Edit",
                        "--allowedTools", ([claudeThreadReadTools] + claudeDraftWriteRules(draft)).joined(separator: " "),
                        "--disallowedTools", claudeThreadDeniedTools + " NotebookEdit WebFetch WebSearch Task"]
                for d in r.addDirectories { args += ["--add-dir", d.path] }
                args += ["--add-dir", draft.path]
            case .writeInWork(let dir):
                // readableDirs is deliberately NOT added here: every `--add-dir` also grants
                // Edit/Write, not just read access, so adding the intake root (the integrator's
                // one readableDir) would let it write outside its own work dir — the integrator
                // only ever needs to read plan.md/changes.json, which already live under `dir`.
                args = claudeHead(r) + claudeStreaming + [
                        "--json-schema", r.schemaJSON, "--permission-mode", "acceptEdits",
                        // `--tools` makes Read/Edit/Write the ONLY tools that exist, not just
                        // the only pre-approved ones (probed: the init event lists exactly
                        // these three); the denies below stay as defense in depth.
                        "--tools", claudeWriteTools, "--allowedTools", claudeWriteTools, "--disallowedTools", claudeWriteDeniedTools,
                        "--add-dir", dir.path]
            }
            args += claudeIsolation
            if let s = r.resumeSessionID { args += ["--resume", s] }
            // Without these unset, a claude spawned from inside Claude Code silently skips
            // saving its transcript — and then `--resume` has nothing to resume.
            return ("claude", args, ClaudeProfile.childSessionVariables)
        case .grok:
            var args = ["-p", r.prompt, "--json-schema", r.schemaJSON, "-m", r.model]
            // An empty effort means "the model's own default" — `--reasoning-effort ""` would be
            // rejected as an unknown level, failing the seat over a knob nobody set.
            if !r.effort.isEmpty { args += ["--reasoning-effort", r.effort] }
            // A thread turn's shell runs compound commands (`git log … | head`), which `dontAsk`
            // cancels as needing approval, ending the turn (probed, grok 1.0.30, 2026-11-03);
            // `auto` runs them and still honours every deny rule. The sandbox is the boundary.
            args += ["--cwd", r.cwd.path] + grokCommon + ["--permission-mode", r.access == .threadRead ? "auto" : "dontAsk"]
            switch r.access {
            // A thread turn gets grok's shell: the agent sandbox, not a command pattern, keeps it
            // to reading the repo and the workspace (stream C).
            case .threadRead:
                args += ["--tools", grokThreadTools, "--allow", "Bash"]
                for rule in grokThreadDeniedRules { args += ["--deny", rule] }
            case .readOnly:
                // `readableDirs` needs no flag: `read_file`/`grep` are not path-confined in
                // grok, so the intake dir is already readable. Narrowing reads with
                // `Read(...)` rules would only add a way to lock the seat out of its inputs.
                args += ["--tools", grokReadOnlyTools]
                for rule in grokDeniedRules { args += ["--deny", rule] }
            // The integrator's confinement, on the draft: edits allowed under it only, and
            // `dontAsk` refuses any other. Still no shell.
            // From the draft, not the repo (A1-1): a cwd auto-approval and any project-level
            // config then come from a folder Flight Deck made. Its reads aren't path-confined, so
            // the repo stays readable by the path the prompt gives.
            case .threadWrite(let draft):
                if let i = args.firstIndex(of: "--cwd") { args[i + 1] = draft.path }
                args += ["--tools", grokWriteTools, "--allow", "Edit(\(draft.path)/**)"]
                for rule in grokWriteDeniedRules { args += ["--deny", rule] }
            case .writeInWork(let dir):
                args += ["--tools", grokWriteTools, "--allow", "Edit(\(dir.path)/**)"]
                for rule in grokWriteDeniedRules { args += ["--deny", rule] }
            }
            // Never a title, never bare `--resume` (= the most recent session in this cwd, which
            // with parallel seats is another seat's): always a UUID, which grok treats as an id.
            for rule in grokLoginReadRules(r, home: home) { args += ["--deny", rule] }
            if let s = r.resumeSessionID { args += ["--resume", s] } else { args += ["--session-id", mintGrokSessionID()] }
            return ("grok", args, [])
        case .gemini:
            // agy also serves Claude and GPT-OSS models; a "gemini" seat on one would be
            // counted as the Gemini family by coverage and cross-check (see
            // `GeminiProfile.isGeminiModel`), so it is refused, never run.
            guard GeminiProfile.isGeminiModel(r.model) else { throw .modelOutsideFamily(agent: r.agent, model: r.model) }
            if r.access == .readOnly || r.access == .threadRead { GeminiPlanningProject.install(home: home) }
            return ("agy", geminiArguments(r), [])
        case .opencode:
            return ("opencode", openCodeArguments(r), [])
        }
    }

    /// Every headless `opencode run` (probed on opencode 1.18.34, 2026-10-09 — see
    /// `OpenCodeProfile` for each fact):
    /// - `--format json`: one event per line, each with `sessionID`; the answer is the last
    ///   message's text (`OpenCodeProfile.parse`).
    /// - the schema rides in the prompt — `run` has no schema flag — and `SchemaRepair` resumes
    ///   once on an answer that does not validate;
    /// - `--agent` picks one of the two agents `OpenCodeProfile.environment(…arguments:)`
    ///   defines: read-only (read/grep/glob/list, nothing else exists) or the integrator (those
    ///   plus edits under `--dir` only). Never `--auto`, which approves everything not denied;
    /// - `--dir` is the cwd, stated so the integrator's edit rule is rooted where the run is;
    /// - `-m` only when a model is set: empty means OpenCode's own configured default, and
    ///   `--variant` only when an effort is (it is provider-specific).
    /// Resume is `-s <id>` — the id the run itself reported, never `--continue`, which resumes
    /// the most recent session (another seat's, with parallel seats).
    static func openCodeArguments(_ r: HeadlessRequest) -> [String] {
        let agent: String
        switch r.access {
        case .readOnly: agent = OpenCodeProfile.readOnlyAgent
        case .writeInWork: agent = OpenCodeProfile.integratorAgent
        case .threadRead, .threadWrite: agent = OpenCodeProfile.threadAgent
        }
        var args = ["run", "--format", "json", "--agent", agent, "--dir", r.cwd.path]
        if !r.model.isEmpty { args += ["-m", r.model] }
        if !r.effort.isEmpty { args += ["--variant", r.effort] }
        if let s = r.resumeSessionID { args += ["-s", s] }
        // The message last, after `--`, so a prompt that starts with `-` stays a message.
        args += ["--", r.prompt + OpenCodeProfile.schemaInstruction(r.schemaJSON)]
        return args
    }

    /// Appended to every read-only agy seat's prompt. agy ends a headless turn with NO answer
    /// the moment it auto-denies a tool (probed 2026-10-07), so a seat that "just checks" with a
    /// write or an unsandboxed command loses its whole turn; saying so up front avoids most of
    /// those, and `SchemaRepair` resumes the rest once. The commands are the project's own list,
    /// named in full: on agy 1.5.18 a denied command ends the turn even when a rule denies it by
    /// name, so a seat that reached for `find -exec grep` or `strings` lost its Refine 5
    /// cross-review and then its repair (2026-11-27). Both runs had also wandered into Flight
    /// Deck's own folders and agy's logs, so the note keeps the seat to the files it was given.
    public static let geminiReadOnlyNote: String = {
        let commands = GeminiPlanningProject.readCommands.filter { !$0.hasPrefix("git ") && !$0.hasPrefix("br ") }
        return "\n\n(This run is read-only. view_file reads any file. The only shell commands you may run are "
            + commands.joined(separator: ", ")
            + ", read-only git (log, show, diff, status, ls-files, rev-parse, blame; run git from inside the repository, "
            + "not with -C) and read-only br (list, show, graph, ready). Any other command, find, sed, awk, sort, uniq, "
            + "xargs, a shell or a script included, is refused and ends your turn at once with no answer, and so does "
            + "writing or editing a file. To find files use rg --files or rg -l with -g globs; to search use rg or grep. "
            + "Read the files this prompt names and the project's own files: never search Flight Deck's folders, your "
            + "own logs or conversations, or your home for them.)"
    }()

    /// Every headless `agy` run (probed on agy 1.3.1, 2026-10-07):
    /// - stream-json so the seat shows live activity; the final `result` event carries the same
    ///   object `--output-format json` prints alone.
    /// - `--json-schema` gets the schema INLINE, rewritten by `GeminiSchema` — Gemini refuses a
    ///   `null` inside `enum`, which every strict intake schema with a nullable enum has.
    /// - No `--effort`: the model id carries it (see `GeminiProfile.modelCatalog`).
    /// - No `--print-timeout`: since 1.3.1 it defaults to 0, "wait until the turn completes" —
    ///   the uncapped wait claude and codex seats get (1.2.3 defaulted to 5 minutes).
    /// - `--disable-slash-commands`: a prompt line that starts with `/` stays data.
    static func geminiArguments(_ r: HeadlessRequest) -> [String] {
        var args = ["--output-format", "stream-json", "--json-schema", GeminiSchema.compatible(r.schemaJSON),
                    "--model", r.model, "--disable-slash-commands"]
        switch r.access {
        // A thread turn keeps the planning project's rules: they already allow the reading
        // commands and deny every writer by name.
        case .readOnly, .threadRead, .threadWrite:
            // READ-ONLY IS THE PERMISSION SYSTEM, NOT `--mode plan`. Probed: `--mode plan` only
            // changes the agent's workflow — with permissions skipped it wrote NOTES.md and
            // edited README.md. In the default mode every write needs a permission headless
            // mode cannot grant, so it is auto-denied (no file appeared). Never
            // `--dangerously-skip-permissions`: with it a sandbox-blocked `touch` was simply
            // retried unsandboxed, and succeeded.
            //
            // `--project` carries the READS: agy 1.3.6 auto-denies every shell command and every
            // `view_file` outside the workspace in a headless run, ending the turn (see
            // `GeminiPlanningProject`). No `--sandbox` since 1.3.6: it no longer lets read-only
            // commands run, it hides every directory outside the project from them (so `ls` on a
            // sibling repository fails), and it is not a write boundary either — `sed -i` ran
            // under it inside the workspace (probed 2026-10-15). The project's rules are the
            // boundary: they allow the reading commands and deny every writer by name, and an
            // unsandboxed retry of a denied command is checked against them too (probed).
            args = ["-p", r.prompt + geminiReadOnlyNote] + args + ["--project", GeminiPlanningProject.id]
            for d in r.addDirectories { args += ["--add-dir", d.path] }
        case .writeInWork:
            // `accept-edits` approves edits inside the workspace — the cwd, which `validate`
            // pins to the work dir — and still denies a write outside it (probed: an edit to
            // work/plan.md landed, a write to ../OUTSIDE.md was denied). readableDirs are NOT
            // added: `--add-dir` widens the workspace, i.e. where edits may land.
            args = ["-p", r.prompt] + args + ["--mode", "accept-edits", "--sandbox"]
        }
        // Resume by the id agy itself reported (`conversation_id`) — probed: the resumed turn
        // keeps the id and remembers the earlier one. Never `--continue`: it resumes the MOST
        // RECENT conversation, which with parallel seats is another seat's.
        if let s = r.resumeSessionID { args += ["--conversation", s] }
        return args
    }

    /// The complete environment for a child `build` produced, from the caller's resolved
    /// `base` (PATH already repaired). The ONE place triage (`SystemHeadlessRunner`), every
    /// round (`RoundExecutor`) and the rule compiler get it from, so they can't drift. The
    /// CLI's own profile builds it — for claude, the account's settings `env` back underneath
    /// `base` (`--restricted` drops the file that carries it), the account's home bound, and the
    /// child-session scrub — and then `build`'s unsets run, so nothing can re-introduce a
    /// variable `build` removed. `account` nil is the built-in account. `home` is injectable so
    /// a test never reads the operator's own settings. `readable` is a thread turn's workspace:
    /// the only place outside the repo an OpenCode thread agent may read (I3). It is handed in,
    /// not read back off the argv, because no flag in the argv names it.
    public static func environment(
        for command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        base: [String: String], home: URL = FileManager.default.homeDirectoryForCurrentUser,
        account: AgentAccountRef? = nil, readable: [URL] = [], namedPaths: [URL] = []
    ) -> [String: String] {
        var environment: [String: String]
        switch command.executable {
        case ClaudeProfile().binaryName: environment = ClaudeProfile(userHome: home).environment(base: base, account: account)
        case CodexProfile().binaryName: environment = CodexProfile(userHome: home).environment(base: base, account: account)
        // The isolation that keeps a grok seat off the operator's Claude/Cursor hooks and MCP
        // servers is environment, not argv (see `GrokProfile.isolationEnvironment`) — so every
        // grok child, triage and round alike, must come through here.
        case GrokProfile().binaryName: environment = GrokProfile().environment(base: base, account: account)
        case GeminiProfile().binaryName: environment = GeminiProfile().environment(base: base, account: account)
        // The seat's permission set is environment (`OPENCODE_CONFIG_CONTENT`), not argv — so,
        // like grok's isolation, every opencode child must come through here.
        case OpenCodeProfile().binaryName:
            environment = OpenCodeProfile().environment(base: base, account: account, arguments: command.arguments,
                                                        readable: readable, namedPaths: namedPaths)
        default: environment = base
        }
        for key in command.unsetEnvironment { environment.removeValue(forKey: key) }
        return environment
    }
}

public enum HeadlessOutput {
    public enum ParseError: Error, Equatable {
        case noSession, noResult, notJSON(String), isError(String)
        /// No parser for this agent yet (grok/gemini until Tracks G/M land). Unreachable in
        /// practice — `build` refuses first — but a parse that guessed would hand an unvalidated
        /// answer to the round.
        case agentNotImplemented(AgentID)
    }

    public static func parse(_ agent: AgentID, stdout: Data) throws -> (sessionID: String, structured: Data) {
        switch agent {
        case .codex:
            var session: String?, text: String?
            for line in stdout.split(separator: UInt8(ascii: "\n")) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                if obj["type"] as? String == "thread.started" { session = obj["thread_id"] as? String }
                if obj["type"] as? String == "item.completed",
                   let item = obj["item"] as? [String: Any], item["type"] as? String == "agent_message" {
                    text = item["text"] as? String
                }
            }
            guard let session else { throw ParseError.noSession }
            guard let text else { throw ParseError.noResult }
            let data = Data(text.utf8)
            guard (try? JSONSerialization.jsonObject(with: data)) != nil else { throw ParseError.notJSON(text) }
            return (session, data)
        case .claude:
            // `--output-format json`'s single object — kept for fixtures recorded before claude
            // seats streamed.
            if let obj = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] {
                guard let session = obj["session_id"] as? String else { throw ParseError.noSession }
                return (session, try claudeStructured(obj))
            }
            // stream-json: the session id is on the leading `system/init` line (and every
            // event after it); the answer is the final `result` event. A stream that never got
            // that far — killed, crashed — has no answer, whatever it said on the way.
            var session: String?, result: [String: Any]?
            for line in stdout.split(separator: UInt8(ascii: "\n")) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                if let s = obj["session_id"] as? String { session = s }
                if obj["type"] as? String == "result" { result = obj }
            }
            guard let session else { throw ParseError.noSession }
            guard let result else { throw ParseError.noResult }
            return (session, try claudeStructured(result))
        case .grok:
            return try grokParse(stdout)
        case .gemini:
            return try geminiParse(stdout)
        case .opencode:
            return try openCodeParse(stdout)
        }
    }

    /// `opencode run --format json` (see `OpenCodeProfile.parse`). An `error` event wins over
    /// any answer — `run` exits 0 on a failed turn, so it is the only failure signal there is.
    private static func openCodeParse(_ stdout: Data) throws -> (sessionID: String, structured: Data) {
        let run = OpenCodeProfile.parse(stdout)
        if let error = run.error { throw ParseError.isError(error) }
        guard let session = run.sessionID else { throw ParseError.noSession }
        guard let answer = run.answer else { throw ParseError.noResult }
        let text = OpenCodeProfile.jsonText(in: answer)
        let data = Data(text.utf8)
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else { throw ParseError.notJSON(answer) }
        return (session, data)
    }

    /// grok `--output-format streaming-messages-json`: NDJSON whose every line carries
    /// `session_id`, ending in one `result` line with the answer (`structured_output` under
    /// `--json-schema`). Also accepts the single-object `--output-format json` shape
    /// (`sessionId`, `text`), which `--json-schema` alone implies — so a run whose explicit
    /// format grok ever stops honouring still parses instead of pausing the round.
    private static func grokParse(_ stdout: Data) throws -> (sessionID: String, structured: Data) {
        var session: String?, result: [String: Any]?
        for line in stdout.split(separator: UInt8(ascii: "\n")) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            // A run that failed before starting a session reports `"session_id":""` (probed:
            // signed out, grok 1.0.30) — empty is "none", never an id to resume.
            if let s = obj["session_id"] as? String ?? obj["sessionId"] as? String, !s.isEmpty { session = s }
            if obj["type"] as? String == "result" || (obj["type"] == nil && obj["text"] != nil) { result = obj }
        }
        if var failed = result, failed["is_error"] as? Bool == true {
            // Checked before the session: a failed run's error is the more useful report, and it
            // may have no session at all. Its reason is in `errors[]` (strings, probed), with
            // `result` absent — surface that rather than the bare subtype.
            if failed["result"] == nil, let errors = failed["errors"] as? [Any], !errors.isEmpty {
                failed["result"] = errors.map { ($0 as? [String: Any])?["message"] as? String ?? "\($0)" }.joined(separator: "; ")
            }
            throw ParseError.isError(failed["result"] as? String ?? failed["subtype"] as? String ?? "is_error")
        }
        guard let session else { throw ParseError.noSession }
        guard var result else { throw ParseError.noResult }
        if result["result"] == nil, let text = result["text"] as? String { result["result"] = text }
        if result["structured_output"] == nil, let structured = result["structuredOutput"] { result["structured_output"] = structured }
        return (session, try claudeStructured(result))
    }

    /// `agy --output-format stream-json`: `{"event":"init","conversation_id":…}` first, then
    /// `step_update`s, then `{"event":"result","result":{…}}` — the same object
    /// `--output-format json` prints alone, which is accepted too. The answer is ONLY
    /// `structured_output`: the `response` text can carry keys the schema forbids (probed:
    /// `{"plan":"417","toolAction":…,"toolSummary":…}` beside a clean `structured_output`). A
    /// result whose `status` is not `SUCCESS` holds an error, not an answer — and a signed-out
    /// run reports one with an EMPTY conversation id, so the status is checked before the id.
    private static func geminiParse(_ stdout: Data) throws -> (sessionID: String, structured: Data) {
        guard let result = geminiResult(stdout) else {
            throw geminiSession(stdout) == nil ? ParseError.noSession : ParseError.noResult
        }
        let status = result["status"] as? String ?? ""
        let error = result["error"] as? String
        // agy's own retry after one reply ran past the 64K-token cap: it asks the model to go on
        // more briefly, the model then finishes with a whole answer, and agy still ends the turn
        // ERROR with that notice (agy 1.5.18, a Polish 5 seat, 2026-11-27: `structured_output`
        // held its 5.5 KB patch). An answer is an answer; validation still checks it.
        let retriedPastTheCap = error?.hasPrefix(Self.geminiOutputCapNotice) == true
            && result["structured_output"].map { !($0 is NSNull) } == true
        guard status == "SUCCESS" || retriedPastTheCap else {
            throw ParseError.isError(error ?? (status.isEmpty ? "no status" : status))
        }
        guard let session = geminiSession(stdout) else { throw ParseError.noSession }
        if let structured = result["structured_output"], !(structured is NSNull) {
            return (session, try JSONSerialization.data(withJSONObject: structured, options: .fragmentsAllowed))
        }
        // SUCCESS with no answer: agy auto-denied a tool and stopped (`denied_actions`).
        let denied = (result["denied_actions"] as? [[String: Any]] ?? []).compactMap { $0["action"] as? String }
        throw ParseError.isError(GeminiProfile.answerlessTurnMarker
            + (denied.isEmpty ? "" : " (denied: \(denied.joined(separator: ", ")))"))
    }

    /// How agy's `error` begins when a reply hit the output cap and it asked the model to go on.
    static let geminiOutputCapNotice = "Your previous response was cut off because it exceeded the output token limit"

    private static func geminiResult(_ stdout: Data) -> [String: Any]? {
        if let obj = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any], obj["event"] == nil { return obj }
        var result: [String: Any]?
        for line in stdout.split(separator: UInt8(ascii: "\n")) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if obj["event"] as? String == "result" { result = obj["result"] as? [String: Any] }
        }
        return result
    }

    private static func geminiSession(_ stdout: Data) -> String? {
        if let s = geminiResult(stdout)?["conversation_id"] as? String, !s.isEmpty { return s }
        for line in stdout.split(separator: UInt8(ascii: "\n")) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if let s = obj["conversation_id"] as? String, !s.isEmpty { return s }
        }
        return nil
    }

    /// The session a run reported even when its output did not parse — so a failed run can
    /// still be resumed (`SchemaRepair`). agy only: claude and codex runs keep reporting no
    /// session on a parse failure, exactly as before.
    public static func reportedSession(_ agent: AgentID, stdout: Data) -> String? {
        switch agent {
        case .gemini: return geminiSession(stdout)
        // OpenCode has no native schema, so an answer that is not JSON is the normal thing
        // `SchemaRepair` resumes — which needs the session the run reported.
        case .opencode: return OpenCodeProfile.parse(stdout).sessionID
        default: return nil
        }
    }

    /// The structured answer in a claude `result` object. `is_error` means `result` holds the
    /// error text, not an answer — parsing it as one would pass a JSON-shaped error message
    /// off as the seat's output.
    private static func claudeStructured(_ obj: [String: Any]) throws -> Data {
        if obj["is_error"] as? Bool == true {
            throw ParseError.isError(obj["result"] as? String ?? obj["subtype"] as? String ?? "is_error")
        }
        if let structured = obj["structured_output"] {
            return try JSONSerialization.data(withJSONObject: structured)
        }
        guard let text = obj["result"] as? String else { throw ParseError.noResult }
        let data = Data(text.utf8)
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else { throw ParseError.notJSON(text) }
        return data
    }
}
