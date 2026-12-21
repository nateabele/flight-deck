import FleetKit
import Foundation
import IntakeKit

/// One entry from codex's `thread/list` — trimmed to exactly what `threads(inDirectory:)`'s
/// caller (`CodexPinReconciler`) needs to tell whether a tab is still driving the thread its
/// session record is pinned to. Do not widen this "while you're here"; everything else in a
/// `thread/list` entry (status, preview, gitInfo, turns, …) is deliberately left unmapped.
struct CodexThreadSummary {
    let id: UUID
    let path: String?
    let name: String?
    let updatedAt: Int
}

/// The cap `threads(inDirectory:)` passes as `thread/list`'s `limit`. `CodexPinReconciler`
/// only ever looks at the newest few threads, so there is no reason to ask codex for more.
private let codexThreadListLimit = 10

/// Codex conformance, driven over `codex app-server` JSON-RPC rather than by typing at a pty.
///
/// The inversion versus claude is deliberate and forced by the tool: codex assigns thread
/// ids itself, so identity is *returned* rather than minted. What matters is that it is
/// still known before a terminal exists, which is the property the rest of the app relies on.
@MainActor
struct CodexAdapter: AgentAdapter {
    static let id: AgentID = .codex

    /// The headless facet (unify brief R3): the profile planning runs this agent through.
    nonisolated static var profile: any AgentProfile { AgentProfiles.profile(for: id) }

    /// **Typed at the pty, never through the app-server — and the distinction is permanent.**
    ///
    /// The app-server route is genuinely closed: a codex tab is a `codex resume <id>` TUI
    /// holding the thread's writer lock, and `prepare`'s own probe recorded the answer,
    /// `thread/resume failed: thread <id> already has an active writer (code -32600)`.
    /// Metadata survives that lock — which is why `thread/name/set` renames work — but a turn
    /// does not. Nothing here changes that; `CodexTextChannel` types at the terminal, exactly
    /// as a person would.
    ///
    /// The pty route was never closed either, only unbuilt on a reason that was wrong. The
    /// shipped refusal held that `InputBar` "keys on `❯`, a glyph a bare shell prompt also
    /// draws" — but codex draws `›` (U+203A), so `InputBar` matched nothing on a codex screen
    /// and could not have confused the two. See `CodexTextChannel` for what actually makes it
    /// safe (codex's own status line, as a positive discriminator) and for why the draft is
    /// restored by re-typing rather than by the Ctrl-Y ring codex was never shown to keep.
    static let textChannel: AgentTextChannel? = CodexTextChannel()
    /// Carries a conversation to another account's home (`AgentID.conversationTransfer`).
    static let conversationTransfer: AgentConversationTransfer? = CodexConversationTransfer()

    /// **The stage `thread/name/set` cannot reach.** That call renames the thread's own
    /// metadata over JSON-RPC, but it types nothing at the pty a running `codex resume` is
    /// drawing — so left alone, the terminal keeps the old name on screen and
    /// `CodexNameWatcher` tails that stale name straight back into the sidebar, making a
    /// rename that DID succeed look like it reverted. This is what types `/rename` at the
    /// terminal the way claude's rename already does, so the screen agrees with the rename
    /// the moment codex answers.
    ///
    /// The same value `textChannel` holds, not a second type — the modal reader needs
    /// `composer(_:)` and `hasFooter`, which live on `CodexTextChannel` alone.
    static let renameTyping: AgentRenameTyping? = CodexTextChannel()

    /// **The closer of the two, and now a separate question.** Driving a dialog needs no
    /// input box and no kill ring, so everything blocking `textChannel` above is irrelevant
    /// to it: codex's approval list is nearer `ChoiceDialog`'s model than claude's own —
    /// contiguous numbering, one marker on the focused row, blank-line termination, a stable
    /// footer, and an echoed prompt that carries the marker with no number — so
    /// marker-and-number-and-neighbour is the right defence there too.
    ///
    /// What does NOT transfer is the row ordering: codex's row 1 is a durable grant (`Yes,
    /// and don't ask again for commands that start with …`) and row 2 is deny, so "the first
    /// row, and only ever the first row" is exactly as load-bearing for codex as
    /// `SessionStore.answerPrompt` says it is for claude, and must be proved from a capture
    /// rather than inherited — which is why `AgentDialogDriver.allowRow` has no default, and
    /// why `CodexDialogDriver.allowRow` states codex's own from codex's own screen.
    ///
    /// **What this does and does not turn on.** It makes `answerPrompt` willing to drive a
    /// codex dialog; it does not make one reachable from a phone, because
    /// `openPromptReader` below is `nil`. Live approval screens now supply waiting status,
    /// but prompt identity still has no transcript source. This remains stated as `nil`
    /// rather than hidden inside a name check.
    static let dialogDriver: AgentDialogDriver? = CodexDialogDriver()

    /// Codex's own error-kind allowlist, since the rollout carries no transience flag — see
    /// `CodexTurnRecovery`.
    static let turnRecovery: AgentTurnRecovery? = CodexTurnRecovery()

    /// Codex assigns thread ids itself, so identity is *returned* rather than minted — and
    /// the round trip can come back saying the thread is gone, which is why a restored codex
    /// tab has its resume text deferred until `rebind` has settled it.
    static let negotiatesIdentity = true

    /// A probed binary, a spawned `codex app-server` and a completed handshake, before
    /// `prepare` or `rebind` can be called at all. See `SessionStore.startCodex`, which owns
    /// the per-account memoization this predicate gates.
    static let needsRuntimeStart = true

    /// Codex has no per-account status directory: it reports through its app-server, and
    /// `CodexRuntime` is what turns that into a status. A `claude` registry scan can neither
    /// confirm nor refute a codex thread.
    static let hasStatusRegistry = false

    /// **Trim, control-strip and cap — and NO shell-metacharacter strip, which is a
    /// deliberate change to shipped behaviour.**
    ///
    /// `SessionStore.rename` used to run every agent's title through
    /// `ClaudeSession.sanitizedName`, whose metacharacter strip existed because claude's
    /// rename is *typed at a pty that may be a bare shell*. **Codex's name also reaches a
    /// pty** — `renameTyping` above is a `CodexTextChannel`, and its `submitRename` types
    /// `/rename` and then the name itself — but never a *shell*: it types into a rename modal
    /// codex drew, and escapes rather than typing **the name** when it cannot read that modal
    /// (the fixed `/rename` literal is already out; the guard withholds the user's own string,
    /// the only part a strip would have touched), while
    /// `thread/name/set` over JSON-RPC is what actually commits the name. It is the absence of
    /// a shell on the path, not the absence of a pty, that made the strip pointless — so it
    /// bought nothing and cost the user their punctuation: `fix build (part 2)` became
    /// `fix build part 2` in codex's own thread list, in `session_index.jsonl`, and in the
    /// sidebar.
    ///
    /// Control characters are still stripped, and that is not the shell rule under another
    /// name: a newline in a title breaks a sidebar row whatever the channel. See `AgentTitle`.
    nonisolated static func sanitizedTitle(_ raw: String) -> String? {
        AgentTitle.sanitized(raw, removing: CharacterSet())
    }

    /// **`nil`, and that is an answer rather than a gap.** A codex thread's name lives in
    /// `session_index.jsonl` and reaches the store through `CodexNameWatcher`; the rollout
    /// carries conversation content, not a name. Returning claude's parser here would hand a
    /// codex rollout to a claude JSONL parser, which is exactly what the store's default did.
    nonisolated static func title(fromTranscriptAt url: URL) -> String? { nil }

    nonisolated static func timelineItems(inLine line: String, at offset: Int) -> [TimelineItem] {
        CodexTimelineMapper.items(inRolloutLine: line, at: offset)
    }

    /// `<home>/auth.json` → the `email` claim of `tokens.id_token`.
    nonisolated static let homeMarkerFile = "auth.json"

    nonisolated static func identity(fromHomeData data: Data) -> AccountIdentity? {
        AccountDirectory.codexIdentity(from: data)
    }

    /// Native pending requests are read directly from the account's bridge by PromptService.
    /// They are not rollout records, so no transcript parser can supply their identity.
    static let openPromptReader: AgentOpenPromptReader? = nil

    static let searchCorpus: AgentSearchCorpus? = CodexSearchCorpus()
    static let cloudCatalog: AgentCloudCatalog? = nil

    /// Shared-daemon dialogs are answered by request id; legacy and local TUI dialogs
    /// keep the screen driver. SessionStore chooses using the offer's identity.
    static let promptResponder: AgentPromptResponder? = CodexPromptResponder()

    let rpc: CodexRPC
    var nativeDialogs: CodexNativeDialogs?
    var sharedSocketPath: String?
    /// Known to share no daemon: this codex predates it. Neither this nor a `sharedSocketPath` is "not
    /// known yet".
    var isStandalone = false

    /// Deadline for `read`, in seconds. `CodexRPC.request` has none of its own — only the
    /// handshake verifier produces `.timeout` — and `read` is the one call a *restored* tab
    /// waits on before anything can be typed at it. A property rather than an argument so it
    /// stays out of the `AgentAdapter.rebind` signature, which is not codex's to shape.
    var readTimeout: Double = 5

    /// Set by `SessionStore.startCodex` from the probed codex version, before `prepare` can
    /// be reached — `nil` means this codex predates the `historyMode` param, and its own
    /// default is already `legacy`; a non-nil value is always `"legacy"`. See
    /// `CodexThreadOptions.asThreadStartParams(cwd:historyMode:)` for why pinning it here is
    /// deliberate rather than a `config.toml` override this app should be leaving alone.
    var historyMode: String?

    /// The seam `prepare`'s history-contract check calls through, so the diagnostic added
    /// there is testable without a real codex on disk. Defaults to an actual filesystem
    /// check, matching `CodexVersionProbe.run`'s injected default for the same reason: a
    /// test may override it, production never needs to.
    var rolloutExists: @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }

    /// `flightdeck`'s own control socket, learned from `SessionStore` (see its `controlSocket`
    /// `didSet` and `makeCodexStackIfNeeded`) rather than passed in per-call: every launch line
    /// this adapter types needs it, and it is the same value for the lifetime of the app, not
    /// something that varies per session. `nil` by default and until `SessionStore` sets it, so
    /// a codex tab launched before that happens (or under a UITest reset, which leaves it `nil`
    /// on purpose) types exactly what it typed before this feature existed — see
    /// `CodexControlAccess` for what a non-nil value adds to the command line.
    var controlSocket: URL?

    /// Set by `SessionStore.startCodex` from the probed codex version, alongside
    /// `historyMode`. The grant rides on codex's experimental `network_proxy` feature and was
    /// verified only on codex-cli 0.155.1 and 0.157.1; an older codex could reject the flags
    /// and fail the tab's launch, or honour them differently. `false` until probed, so a codex
    /// that was never version-checked gets no flags rather than an untested feature. See
    /// `CodexVersionProbe.controlAccessMinimumVersion`.
    var controlAccessSupported = false

    /// The account's `CODEX_HOME`, whose `config.toml` may choose a sandbox that Preferences leaves
    /// open. Set by `SessionStore`; nil in a bare adapter, which then knows of no such choice.
    var configDirectory: URL?
    /// Set with `controlAccessSupported`, from the probed codex version. Until then, and on a codex
    /// below `CodexVersionProbe.approvalsReviewerMinimumVersion`, the guided permission profile is
    /// left off: without a reviewer its `on-request` would put every approval before a person.
    var approvalsReviewerSupported = false

    /// Flight Deck's session-start orientation (`AgentOrientation`), given to every thread this
    /// adapter starts. Set by `SessionStore` with `historyMode`; `nil` (tests, a missing plugin)
    /// sends nothing. See `orient` in `prepare` for how it reaches the model.
    var orientation: String?

    /// The guided orientation (`GuideLaunch.orientation`), sent after `orientation`. Nil unless
    /// this copy of the adapter starts a thread for a guided project: the account's adapter is
    /// shared by projects that are not, so `SessionStore.guiding` sets it on a copy per tab.
    var guideOrientation: String?

    /// The guided variables for this thread's commands: `GuideLaunch.environment` for a guided
    /// project, `GuideLaunch.standDown` for any other on an account whose home holds the guide
    /// skills, and empty otherwise. Set like `guideOrientation`, on a copy per tab. On the shared
    /// daemon a command runs in the app-server's environment, which is whichever tab started it, so
    /// a tab's own variables never reach its thread and another tab's may. Probed on codex-cli
    /// 0.177.4: the table merges with the user's own `shell_environment_policy.set`, and wins over
    /// the server's environment on `thread/start` and `thread/resume`.
    var guideEnvironment: [String: String] = [:]

    /// The guide's question and end-of-turn hooks for this thread, set with `guideOrientation` and nil
    /// like it. See `CodexGuideHooks`.
    var guideHooks: CodexGuideHooks?

    /// The `/switch-account` hook, given to every thread on the shared daemon, and the pre-edit hook
    /// with it, given to a Flight Control tab's; or nil for none (a Debug build, a bundle without the
    /// plugin, a codex with no shared daemon). Set by `SessionStore.startCodex` with `orientation`. See
    /// `CodexSwitchAccountHook`.
    var switchAccountHook: CodexSwitchAccountHook?

    /// Trusts the hooks of `switchAccountHook` and `guideHooks` on `threadID`, so codex runs them and the
    /// TUI that attaches next does not ask the user to review them. Idempotent and quiet: hooks that are
    /// already trusted (every thread after the first) cost one `hooks/list` and no write. Best
    /// effort, like `orient`: a thread whose hooks could not be trusted still works.
    /// `$switch-account` then reaches the model, whose skill runs the same CLI, the commit guard
    /// still checks the files, and `GuideGate` still answers a guided tab.
    private func trustHooks(_ threadID: String) async {
        // Joined, not replaced: the edit hook and the guide's question hook are on the same event.
        let commands = (switchAccountHook?.commands ?? [:]).merging(guideHooks?.commands ?? [:], uniquingKeysWith: +)
        guard sharedSocketPath != nil, !commands.isEmpty else { return }
        do {
            let listing = try await rpc.request("hooks/list", ["threadId": threadID], timeoutSeconds: readTimeout)
            let edits = CodexSwitchAccountHook.trustEdits(fromHooksList: listing, commands: commands)
            guard !edits.isEmpty else { return }
            _ = try await rpc.request("config/batchWrite", CodexSwitchAccountHook.batchWriteParams(edits),
                                      timeoutSeconds: readTimeout)
        } catch {
            NSLog("[CodexAdapter] could not trust Flight Deck's hooks on thread \(threadID): \(error)")
        }
    }

    /// Start, then name, then archive/unarchive. NOT optional and NOT reorderable.
    ///
    /// `thread/start` does not persist anything: no `threads` row, no rollout file, even
    /// with the app-server left alive. `thread/name/set` — issued to the same app-server
    /// process — commits it. This is the `legacy` history contract, which
    /// `CodexAdapter.historyMode` pins on codex builds new enough to accept it; see the guard
    /// below for what changes under `paginated`, codex-cli 0.151.0's new default. Skip the
    /// name and `codex resume <id>` dies with `ERROR: No saved session found with ID …`,
    /// which is a tab that can never launch. Naming costs nothing anyway: the tab already
    /// has the title we want to set. The archive/unarchive round trip that follows releases
    /// the writer lock
    /// `thread/start` took out — see the comment at that call below for why it exists and
    /// must come after naming, not before.
    /// Adds the orientation to a new thread as one developer message, and in a guided project the
    /// guided orientation as a second, in the same request so the two cannot arrive apart. A
    /// developer message is additive: `developerInstructions` would REPLACE the user's own `developer_instructions`,
    /// and a SessionStart hook passed with `-c` is never trusted (codex 0.166 reads hook trust
    /// only from the stored config). Probed on codex-cli 0.166.0 in Flight Deck's own order:
    /// start, name, inject, archive, unarchive, then `thread/resume` from a second app-server;
    /// the model read the text, and the user's AGENTS.md still loaded. Here, after naming, so the
    /// item lands in the rollout `thread/archive` then moves; a resumed thread already holds it,
    /// so `rebind` sends nothing. Best effort: a tab without the orientation still works, so a
    /// failure is logged and never fails the launch.
    private func orient(_ threadID: String) async {
        let texts = [orientation, guideOrientation].compactMap { $0 }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return }
        do {
            _ = try await rpc.request("thread/inject_items", [
                "threadId": threadID,
                "items": texts.map { text -> [String: Any] in
                    ["type": "message", "role": "developer", "content": [["type": "input_text", "text": text]]]
                },
            ], timeoutSeconds: 10)
        } catch {
            NSLog("[CodexAdapter] could not give thread \(threadID) the session-start orientation: \(error)")
        }
    }

    func prepare(for session: Session, options: AgentOptions) async throws -> AgentBinding {
        let params = sessionParams(options, for: session)
        let result = try await rpc.request("thread/start", params)

        guard let thread = result["thread"] as? [String: Any],
              let raw = thread["id"] as? String,
              let id = UUID(uuidString: raw)
        else { throw CodexRPCError.malformed("thread/start returned no usable thread id") }

        // Commit — under the `legacy` history contract this call is pinned to; see the
        // guard below for `paginated`. A failure here must propagate: a bound-but-uncommitted
        // thread is worse than no tab, because it looks fine until the terminal reports it
        // cannot resume.
        //
        // Cross-agent audit (spec rule: no failure or recovery path may rename a
        // conversation): codex is compliant. `prepare` is reached only from a user action
        // (`newSession`) or from `rebind`'s thread-gone recovery branch below — and in both
        // cases this `thread/name/set` names a BRAND-NEW thread, not the user's real one;
        // under `legacy` history, codex simply cannot persist a thread without naming it. So
        // on the recovery path the user's real conversation is never renamed — it is gone,
        // and a fresh, separately named thread takes its place. One residual asymmetry
        // versus claude: claude's recovery path (the `AgentAdapter.rebind` default) writes
        // no name at all, while codex's writes `session.title` onto the new thread.
        _ = try await rpc.request("thread/name/set", ["threadId": raw, "name": session.title])

        // Confirm the rollout `thread["path"]` names actually exists, RIGHT HERE and nowhere
        // else — both facts below came from driving a live app-server, not from reasoning
        // about it, and moving this check breaks it in opposite directions:
        //
        // - Under `legacy` history, the rollout does NOT exist the instant `thread/start`
        //   above returns, and DOES exist the instant `thread/name/set` above returns —
        //   verified deterministically across four consecutive threads. So this cannot move
        //   before naming: it would fire on every healthy thread.
        // - `thread/archive` below MOVES the rollout out of `sessions/` as part of releasing
        //   the writer lock. So this cannot move after archiving either: it would fire on
        //   every healthy thread, for the opposite reason. (An early probe in this
        //   investigation looked flaky for exactly that reason before the move was
        //   understood.) No polling, no retry, no sleep — it is deterministic at this one
        //   point and nowhere else.
        //
        // What it exists to catch: codex-cli 0.151.0 flipped the default thread-history
        // contract from `legacy` to `paginated`, under which nothing writes a rollout for a
        // thread that has taken no turn yet — so `thread/archive` below would instead fail
        // with codex's own `-32600 no rollout found for thread id <id>`, a message that names
        // a symptom of codex's internals rather than a cause anyone reading it can act on.
        // `historyMode` already pins `legacy` on codex builds new enough to accept it, which
        // is why this should never actually fire on a supported install — it exists to report
        // the next contract change by name, rather than as another opaque `-32600`.
        // The two branches below read `historyMode` rather than the probed codex version
        // (which this adapter does not hold) because they say genuinely different things: a
        // `nil` codex was sent no pin at all and may simply be too old to have one; a
        // `"legacy"` codex was asked for the contract explicitly and still did not honor it.
        //
        // Two guards, not one, because an absent `path` and a present-but-missing rollout are
        // different failures with different causes: the first means codex's `thread/start`
        // response itself changed shape (a `path` field renamed or dropped), which a
        // history-contract message would misdiagnose; the second is the history-contract
        // problem this whole check exists to catch. Still one point-in-time check apiece — no
        // retry, no polling.
        guard let path = thread["path"] as? String else {
            throw AgentLaunchError.prepareFailed(
                "Codex's thread/start response named no rollout path for this thread, so "
                    + "Flight Deck cannot confirm it was persisted."
            )
        }
        guard rolloutExists(URL(fileURLWithPath: path)) else {
            throw AgentLaunchError.prepareFailed(historyMode == nil
                ? "this Codex build did not persist the new thread's history, and Flight "
                    + "Deck sent it no history-mode pin because it predates the 0.151.0 "
                    + "threshold that pin needs — try codex-cli 0.151.0 or newer."
                : "this Codex build did not persist the new thread's history even though "
                    + "Flight Deck asked it for the legacy history contract — it may no "
                    + "longer honor that pin. Try a codex-cli version Flight Deck supports.")
        }

        // Release the writer lock `thread/start` just took, or `codex resume <id>` — what
        // `launchCommand` spawns next, in its own pty — refuses on codex-cli 0.148.0 with
        // `thread/resume failed: thread <id> already has an active writer (code -32600)`.
        // Re-verified on 0.151.0: a second connection resuming an unarchived thread still
        // gets the same refusal, so this release is still required under `legacy` history.
        // This app-server is the one long-lived process that created the thread, and it
        // cannot simply be stopped: a thread belongs to the process that created it, and
        // this same process is also what renames it and reads its status later.
        //
        // `thread/unsubscribe` looks like the obvious release and is NOT one — probed
        // directly against a live app-server: it answers `{"status":"unsubscribed"}` while
        // the thread stays in `thread/loaded/list` and the lock stays held. What actually
        // works, also probed directly: `thread/archive` followed by `thread/unarchive` on
        // the same connection unloads the thread (`thread/loaded/list` goes from `[<id>]`
        // to `[]`) and releases the lock, and a real `codex resume` TUI then attaches with
        // this app-server still alive. The round trip is otherwise inert: it writes nothing
        // to `session_index.jsonl` (so `CodexNameWatcher` sees no spurious title event), and
        // `thread/name/set`/`thread/read` still succeed here afterward even while the TUI
        // holds the thread as writer — so `rename` and `read`/`rebind` need no change.
        //
        // A failure between these two calls must still propagate, same reasoning as the
        // naming commit above — but here the failure mode is worse than "no tab": if
        // `thread/archive` succeeds and `thread/unarchive` then fails, the thread is left
        // archived, and codex refuses to resume it at all ("session is archived. Run `codex
        // unarchive <id>`") rather than merely refusing while the lock is held. Swallowing
        // that and returning success anyway would hide it behind a tab that looks bound and
        // then can never launch, which is strictly harder to diagnose than today's lock
        // error. So this throws rather than catches, exactly like the naming commit: a
        // caller that sees `prepare` fail here knows to retry or fall back, rather than
        // discovering the break only when the terminal reports it.
        await orient(raw)
        await trustHooks(raw)

        if sharedSocketPath == nil {
            _ = try await rpc.request("thread/archive", ["threadId": raw])
            _ = try await rpc.request("thread/unarchive", ["threadId": raw])
        }

        return AgentBinding(
            conversationID: id,
            transcriptURL: URL(fileURLWithPath: path)
        )
    }

    /// The only case this serves for codex is identity ALREADY settled — a tab restored
    /// from a snapshot. Codex cannot mint an id locally, so unlike claude this never
    /// negotiates anything; it reads straight off what the store already holds and must
    /// not touch the app-server (a restore that happens before any process exists).
    func binding(for session: Session) -> AgentBinding {
        AgentBinding(
            conversationID: session.pinnedConversationID,
            transcriptURL: session.transcriptPath.map { URL(fileURLWithPath: $0) }
        )
    }

    func location(for session: Session) -> AgentLocation {
        // `prepare` passes transcriptDirectory as codex's own thread cwd via
        // `asThreadStartParams(cwd:historyMode:)`, and `launchCommand` requires the pty to be
        // spawned there.
        AgentLocation(workingDirectory: session.transcriptDirectory, binding: binding(for: session))
    }

    /// Launch and resume are the same command: the thread already exists by the time any
    /// terminal opens, so there is no "first run" to distinguish.
    ///
    /// The caller MUST spawn this with the pty's cwd set to the thread's own cwd. Codex
    /// otherwise opens a "Choose working directory" picker that blocks the session behind a
    /// prompt with one sane answer.
    func launchCommand(_ binding: AgentBinding, _ session: Session, _ options: AgentOptions) -> String {
        "codex\(remoteSuffix) resume \(binding.conversationID.uuidString.lowercased())\(optionsSuffix(options, session))\n"
    }

    func resumeCommand(_ binding: AgentBinding, _ session: Session, _ options: AgentOptions) -> String {
        launchCommand(binding, session, options)
    }

    /// The command to type into a freshly cold-created shell for a restored codex tab. If the
    /// pinned thread has a rollout on disk, resume it; if not, the thread never got past the
    /// directory-trust prompt (codex writes no rollout until trust is granted), so `codex
    /// resume` would answer "No saved session found with ID <id>" and exit to a bare shell —
    /// launch a fresh session instead so the user reaches a usable codex.
    ///
    /// KNOWN LIMITATION: the fresh `codex` this falls back to mints a thread the app-server
    /// never started, so the tab's pin stays stale until a later re-pin path picks it up.
    /// Accepted here because this path is non-fatal and rare, and the alternative — a bare
    /// shell — is worse.
    func coldCreateCommand(_ binding: AgentBinding, _ session: Session, _ options: AgentOptions) -> String {
        if let url = binding.transcriptURL, rolloutExists(url) {
            return resumeCommand(binding, session, options)
        }
        return "codex\(remoteSuffix)\(optionsSuffix(options, session))\n"
    }

    private var remoteSuffix: String {
        guard let sharedSocketPath else { return "" }
        return " --remote " + ClaudeSession.shellQuoted("unix://" + sharedSocketPath)
    }

    /// A resume launches another Codex process, so thread/start overrides alone cannot
    /// determine the settings used by its turns. On the shared daemon the TUI refuses every
    /// permission flag; `prepare` and `rebind` hand those to the daemon instead.
    private func optionsSuffix(_ options: AgentOptions, _ session: Session) -> String {
        if sharedSocketPath != nil {
            let args = threadOptions(options).withoutPermissions.launchArguments
            return args.isEmpty ? "" : " " + args.joined(separator: " ")
        }
        let folders = laneFolders(options, session)
        let args = threadOptions(options, adding: folders).launchArguments
        return (args.isEmpty ? "" : " " + args.joined(separator: " ")) + controlAccessSuffix(options, writable: folders)
    }

    /// What a tab in a lane may write beyond its checkout; nothing for any other tab. Only for a
    /// workspace-write sandbox: another choice stands, whether it was made in Preferences or, where
    /// those say nothing, in the account's `config.toml` or the project's `.codex/config.toml`. The
    /// lane has its own copy of the last one.
    private func laneFolders(_ options: AgentOptions, _ session: Session) -> [String] {
        guard let lane = session.lane else { return [] }
        switch threadOptions(options).sandbox {
        case "workspace-write": break
        case nil:
            let configs = [session.workingDirectory, lane.worktree].map { URL(fileURLWithPath: $0 + "/.codex", isDirectory: true) }
                + [configDirectory].compactMap { $0 }
            guard configs.allSatisfy(CodexUserConfig.leavesWorkspaceWrite(configDirectory:)) else { return [] }
        default: return []
        }
        return CodexLaneAccess.folders(project: session.workingDirectory)
    }

    /// The `hooks` table of a thread's `config`: `switchAccountHook`'s hooks, then `guideHooks`'.
    ///
    /// **The guide's question hook is always the second `PreToolUse` group,** behind an empty one when
    /// the thread has no edit hook. Codex keeps trust in the user's config by event and position, for
    /// every thread on the account. With both hooks at position 0, starting a guided thread made the
    /// edit hook of a running Flight Control thread read `modified`, and codex runs only a trusted hook.
    /// Probed on codex-cli 0.177.4, as is the empty group, which holds the position.
    private func hooksTable(editHook: Bool) -> [String: Any] {
        var table = switchAccountHook?.config(editHook: editHook) ?? [:]
        for (event, groups) in guideHooks?.config ?? [:] {
            var first = table[event] as? [[String: Any]] ?? []
            if event == "PreToolUse", first.isEmpty { first = [["hooks": [[String: Any]]()]] }
            table[event] = first + groups
        }
        return table
    }

    /// `thread/start`/`thread/resume` params carrying this tab's settings, permissions
    /// included. On the shared daemon the control-access grant rides in `config` too, since
    /// the `--remote` TUI cannot take it as flags. `editHook` is for a Flight Control tab.
    func sessionParams(_ options: AgentOptions, cwd: String, editHook: Bool = false, laneFolders: [String] = []) -> [String: Any] {
        let thread = threadOptions(options, adding: laneFolders)
        var params = thread.asThreadStartParams(cwd: cwd, historyMode: historyMode)
        if sharedSocketPath != nil, controlAccessSupported {
            let grant = CodexControlAccess.configOverrides(socket: controlSocket, options: thread, writable: laneFolders)
            if !grant.isEmpty {
                params["config"] = (params["config"] as? [String: Any] ?? [:]).merging(grant) { current, _ in current }
            }
        }
        // Daemon only: a TUI with its own app-server runs commands in the tab's own environment.
        if sharedSocketPath != nil, !guideEnvironment.isEmpty {
            params["config"] = (params["config"] as? [String: Any] ?? [:])
                .merging(["shell_environment_policy": ["set": guideEnvironment]]) { current, _ in current }
        }
        // Daemon only: the hooks run in the app-server, and a `codex resume` TUI with its own
        // app-server would need them as flags and a trust of its own.
        let hooks = hooksTable(editHook: editHook)
        if sharedSocketPath != nil, !hooks.isEmpty {
            params["config"] = (params["config"] as? [String: Any] ?? [:]).merging(["hooks": hooks]) { current, _ in current }
        }
        return params
    }

    func sessionParams(_ options: AgentOptions, for session: Session) -> [String: Any] {
        sessionParams(options, cwd: session.transcriptDirectory, editHook: session.flywheelIdentity != nil,
                      laneFolders: laneFolders(options, session))
    }

    /// The text appended after the base `codex`/`codex resume <id>` command, granting this
    /// tab's own sandbox access to `controlSocket` (see `CodexControlAccess`). Empty — not a
    /// lone trailing space — when there is nothing to grant. Both inputs are read here,
    /// at the moment of typing, so it does not matter whether the socket or the
    /// version-probe result reached this adapter first — both do, from different writers.
    private func controlAccessSuffix(_ options: AgentOptions, writable: [String]) -> String {
        guard controlAccessSupported else { return "" }
        let flags = CodexControlAccess.launchFlags(socket: controlSocket, options: threadOptions(options), writable: writable)
        guard !flags.isEmpty else { return "" }
        return " " + flags.joined(separator: " ")
    }

    /// Authoritative title and status for an already-bound thread.
    ///
    /// Used by `rebind` on every restore, and directly by `resumeRestoredCodex`'s follow-up
    /// title read: a session whose codex sat behind the directory-trust or hooks-review
    /// prompt emits nothing until the user clears it, so its title is stale by exactly one
    /// read rather than by a stream of missed notifications.
    ///
    /// Bounded by `readTimeout` rather than left to `CodexRPC.request`, which has no deadline
    /// at all. An app-server that answered `initialize` and then went quiet would otherwise
    /// leave a restored tab suspended here forever, waiting for a resume command that never
    /// gets typed. Same shape as `CodexProcessTransport.verifyHandshake`, and for the same
    /// reason.
    func read(_ binding: AgentBinding) async throws -> (title: String?, activity: SessionActivity?) {
        let rpc = self.rpc
        let threadID = binding.conversationID.uuidString.lowercased()
        let seconds = readTimeout
        return try await withThrowingTaskGroup(of: (String?, SessionActivity?).self) { group in
            group.addTask { @MainActor in
                let result = try await rpc.request("thread/read", ["threadId": threadID])
                let thread = result["thread"] as? [String: Any] ?? [:]
                // The same table `CodexThreadStatus` centralizes everywhere else — it exists
                // because two copies of this mapping once drifted, and the copy that used to
                // live here reported a *working* thread as idle on every reconcile.
                return (
                    thread["name"] as? String,
                    CodexThreadStatus.activity(from: thread["status"] as? [String: Any])
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw CodexRPCError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CodexRPCError.timeout }
            return (title: first.0, activity: first.1)
        }
    }

    /// Asks codex which threads have recently been active in `directory` — the producer half
    /// of `CodexPinReconciler`, which re-pins a tab whose session record points at a thread
    /// the user has since abandoned (typed `codex` fresh at the tab's prompt rather than
    /// letting Flight Deck resume the one it had pinned).
    ///
    /// **`cwd` is matched as an exact string, and a non-matching one is a silent no-op, not a
    /// failure.** Probed live against codex-cli 0.153.4: passing an abbreviated form of a
    /// real cwd came back `data: []` with no error at all. A `/private` prefix, a resolved
    /// symlink, a trailing slash — any normalisation difference between what is passed here
    /// and what codex recorded as the thread's own cwd — is indistinguishable from "no
    /// threads here". This is the failure mode most likely to make `CodexPinReconciler` look
    /// like it simply does not work.
    ///
    /// `sourceKinds` deliberately excludes `exec`: the large majority of rollouts on a typical
    /// machine are `codex exec` runs, and any of them would otherwise be eligible to steal a
    /// binding. `vscode` is kept so a hand-typed `codex resume <another flight-deck thread>`
    /// is still followed. The server does the sorting (newest first); entries come back in
    /// the order it gives them.
    ///
    /// Bounded by `readTimeout`, same shape and same reason as `read(_:)` above: `CodexRPC`
    /// has no deadline of its own, and an app-server that answers `initialize` and then goes
    /// quiet would otherwise wedge whatever calls this — for `CodexPinReconciler`, a clock
    /// tick on the main actor.
    func threads(inDirectory directory: String) async throws -> [CodexThreadSummary] {
        let rpc = self.rpc
        let seconds = readTimeout
        let params: [String: Any] = [
            "cwd": directory,
            "limit": codexThreadListLimit,
            "sortKey": "updated_at",
            "sortDirection": "desc",
            "sourceKinds": ["cli", "vscode"],
        ]
        return try await withThrowingTaskGroup(of: [CodexThreadSummary].self) { group in
            group.addTask { @MainActor in
                let result = try await rpc.request("thread/list", params)
                let entries = result["data"] as? [[String: Any]] ?? []
                // A malformed id must drop only its own entry, not the whole response — one
                // bad row must not lose every other thread it was found alongside.
                return entries.compactMap { entry in
                    guard let raw = entry["id"] as? String, let id = UUID(uuidString: raw)
                    else { return nil }
                    return CodexThreadSummary(
                        id: id,
                        path: entry["path"] as? String,
                        name: entry["name"] as? String,
                        updatedAt: entry["updatedAt"] as? Int ?? 0
                    )
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw CodexRPCError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CodexRPCError.timeout }
            return first
        }
    }

    /// Re-attaches a restored tab to its thread, starting a fresh one if that thread is gone.
    ///
    /// The codex counterpart of `claude --resume <id> || claude --session-id <id>`: a thread
    /// the user archived or deleted between launches must not strand the tab. The caller
    /// re-pins `pinnedConversationID` when the returned id differs.
    ///
    /// Only a refusal that specifically means "no such thread" counts as gone. A timeout, a
    /// closed transport, a malformed request, an unknown method — none of those say anything
    /// about whether the thread exists, and starting a fresh one on that evidence would
    /// re-pin the tab away from the user's real conversation onto an empty one. That is a
    /// worse loss than the one this method exists to prevent, and an unrecoverable one,
    /// because the pin is what remembered where the conversation was. Everything else
    /// propagates, and the caller degrades to the thread it already had.
    func rebind(for session: Session, options: AgentOptions) async throws -> AgentBinding {
        let threadID = session.pinnedConversationID.uuidString.lowercased()
        let existing = AgentBinding(conversationID: session.pinnedConversationID, transcriptURL: nil)
        let activity: SessionActivity?
        do {
            activity = try await read(existing).activity
        } catch CodexRPCError.remote(_, let message)
            where Self.isThreadGone(message: message, threadID: threadID) {
            return try await prepare(for: session, options: options)
        }
        // The `--remote` TUI about to join resumes with no overrides and inherits whatever
        // the daemon holds — codex's own defaults (read-only, on-request) for a thread loaded
        // any other way. Codex 0.164.0 (probed live) applies `thread/resume` overrides only
        // when that call LOADS the thread, and a later bare resume keeps them. So when the
        // thread is idle, drop this connection's own subscription first — the runtime's attach
        // took one — and a thread nobody else holds unloads and reloads with the tab's
        // settings. A thread with a turn in flight is left loaded: its pending approval must
        // survive, and its settings cannot change mid-turn anyway. Best effort throughout: a
        // standalone TUI still holding the writer lock refuses, and the tab must still open.
        if sharedSocketPath != nil {
            if activity != .busy, activity != .waiting {
                _ = try? await rpc.request("thread/unsubscribe", ["threadId": threadID], timeoutSeconds: readTimeout)
            }
            var params = sessionParams(options, for: session)
            params["cwd"] = nil
            params["historyMode"] = nil
            params["threadId"] = threadID
            params["excludeTurns"] = true
            _ = try? await rpc.request("thread/resume", params, timeoutSeconds: readTimeout)
            await trustHooks(threadID)
        }
        return AgentBinding(
            conversationID: session.pinnedConversationID,
            transcriptURL: session.transcriptPath.map { URL(fileURLWithPath: $0) }
        )
    }

    /// Whether a remote error about `threadID` means that thread is GONE, as opposed to
    /// merely refused, malformed or unimplemented.
    ///
    /// This used to be "any `.remote` error at all", which swept up `-32601 method not
    /// found`, `-32602 invalid params`, `-32600 invalid request` and every future
    /// "busy / locked / needs migration" — each of which would have re-pinned the tab onto a
    /// brand-new empty thread and thrown away the pin that remembered where the real
    /// conversation was.
    ///
    /// Establishing the actual signal took a live probe, because the schema does not carry
    /// error semantics, and the answer is not what the JSON-RPC spec would suggest. At
    /// codex-cli 0.147.0, `codex app-server` answers **`-32600` for everything**:
    ///
    ///     thread/read     on a thread that does not exist -> -32600 "thread not loaded: <id>"
    ///     thread/name/set on a thread that does not exist -> -32600 "no rollout found for thread id <id>"
    ///     an unknown method                              -> -32600 "Invalid request: unknown variant `x`"
    ///     a missing required param                       -> -32600 "Invalid request: missing field `threadId`"
    ///
    /// So the code discriminates nothing, and excluding the JSON-RPC reserved range — the
    /// obvious defensive move — would have disabled the gone-detection entirely. The signal
    /// that does discriminate is the message naming the thread we asked about: a protocol
    /// error never echoes the id, and an error about a specific thread always does. Both
    /// conditions are required, so neither a generic failure nor an unrelated message
    /// mentioning a uuid can be read as "gone".
    ///
    /// "thread not loaded" reads like a transient state and is not one. Probed directly: a
    /// thread that exists on disk but is not open in this app-server process answers
    /// `thread/read` **successfully**, with `status.type == "notLoaded"`. Only a thread with
    /// no rollout at all produces the error form.
    /// Takes no error code on purpose: see above, codex answers `-32600` for every one of
    /// these, so the code carries no information to key on.
    static func isThreadGone(message: String, threadID: String) -> Bool {
        let text = message.lowercased()
        guard text.contains(threadID.lowercased()) else { return false }
        return ["not loaded", "no rollout", "not found", "no such thread"]
            .contains { text.contains($0) }
    }

    func rename(_ binding: AgentBinding, to title: String) async throws {
        _ = try await rpc.request("thread/name/set", [
            "threadId": binding.conversationID.uuidString.lowercased(),
            "name": title,
        ])
    }

    /// Codex has its own shell-level login subcommand, so signing in is one command with
    /// nothing to type afterward — unlike claude, which has to be launched and then told
    /// `/login` from inside a running session.
    func loginInvocation(for account: AgentAccount) -> LoginInvocation {
        LoginInvocation(command: "codex login", inject: nil)
    }

    /// A claude payload here is a programming error, not a runtime condition: the store
    /// picks the adapter and the options together. Degrade to defaults rather than trap.
    private func threadOptions(_ options: AgentOptions) -> CodexThreadOptions {
        guard case .codex(let o) = options else { return CodexThreadOptions() }
        return approvalsReviewerSupported ? o : GuideLaunch.withoutCodexProfile(o)
    }

    private func threadOptions(_ options: AgentOptions, adding folders: [String]) -> CodexThreadOptions {
        var thread = threadOptions(options)
        thread.addDirs += folders.filter { !thread.addDirs.contains($0) }
        return thread
    }
}
