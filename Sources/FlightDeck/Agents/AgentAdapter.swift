import FleetKit
import Foundation
import IntakeKit

/// Everything `SessionStore` needs from an agent, and nothing about how that agent works.
///
/// Four responsibilities: establish identity, produce the text typed into the pty, and
/// rename. Observation is deliberately NOT here — it belongs to `AgentRuntime`, because
/// both agents multiplex one source per account across that account's tabs rather than
/// owning a per-tab channel. See the design doc §2.1.
@MainActor
protocol AgentAdapter {
    static var id: AgentID { get }

    /// **This agent's headless facet** (unify brief R3): the IntakeKit `AgentProfile` — model
    /// catalog, error vocabulary, child environment, sign-in check and headless command — that
    /// planning runs it through. `AgentAdapter` is the one per-agent type; the profile is the
    /// part of it the planning runner can see, because the runner is a separate process that
    /// links IntakeKit and has no adapters.
    ///
    /// Every conformer answers `AgentProfiles.profile(for: id)`, the registry the runner uses,
    /// so a tab and a planning run on one agent reach the same answers by construction — no
    /// behaviour lives in two places. `nonisolated` because a profile is `Sendable` and pure,
    /// and its readers (detection, the rule compiler) are not on the main actor.
    nonisolated static var profile: any AgentProfile { get }

    /// Establishes conversation identity BEFORE anything is typed into a terminal.
    ///
    /// This is the load-bearing method. Claude satisfies it by minting a UUID and binding
    /// the process to it; codex satisfies it by asking its app-server and being told. Either
    /// way the caller knows the conversation id and transcript path before a pty exists,
    /// which is what makes title sync and status attribution possible from the first byte.
    func prepare(for session: Session, options: AgentOptions) async throws -> AgentBinding

    /// The binding for a tab whose conversation identity is ALREADY settled: one restored
    /// from a snapshot, or one the agent repointed at another conversation mid-flight.
    ///
    /// Separate from `prepare`, and synchronous, because those two cases are not identity
    /// negotiation — the store already holds the conversation id and is only asking the
    /// agent to describe what goes with it. Every path in `SessionStore` that needs one is
    /// synchronous up to `SessionStore.init` itself (`seedInitialSession` runs inside it),
    /// so an `async` answer there would mean creating tabs after the initializer returns.
    /// `prepare` stays `async` for the one case that genuinely negotiates: a new codex
    /// thread, which cannot be named until its app-server names it.
    func binding(for session: Session) -> AgentBinding

    /// Where this session's agent is working right now, paired with its binding.
    ///
    /// Both shipped agents use `transcriptDirectory` as their working directory, but that is a
    /// coincidence of two implementations, not a derivable rule — so every adapter states its
    /// own answer and the compiler catches one that forgets. The tools subsystem reads through
    /// this accessor alone, not `Session.transcriptDirectory` directly.
    func location(for session: Session) -> AgentLocation

    func launchCommand(_ binding: AgentBinding, _ session: Session, _ options: AgentOptions) -> String
    func resumeCommand(_ binding: AgentBinding, _ session: Session, _ options: AgentOptions) -> String

    /// The binding for a RESTORED tab, settled against what the agent still has.
    ///
    /// `binding(for:)` is a pure read of the pin and cannot tell a conversation that still
    /// exists from one deleted between launches. Claude does not need it to — its resume
    /// command carries its own fallback, `--resume <id> || --session-id <id>` — so the
    /// default below is claude's whole implementation. Codex has no such fallback: `codex
    /// resume <gone>` simply fails, so it settles identity with a round trip here and may
    /// hand back a *different* conversation. The caller re-pins when it does.
    func rebind(for session: Session, options: AgentOptions) async throws -> AgentBinding

    /// Renames the agent's own conversation. Codex sends a request; claude's own leg never
    /// reaches this method at all — see `ClaudeAdapter.rename`'s doc comment for why. Throwing
    /// is legal — the caller keeps the local title either way.
    func rename(_ binding: AgentBinding, to title: String) async throws

    /// The environment that binds a process to this account. Claude answers `CLAUDE_CONFIG_DIR`,
    /// codex `CODEX_HOME`; a third agent answers its own, and no caller ever learns which.
    ///
    /// Composed of `launchEnvironment` plus the account's own variable, so a caller that has
    /// an account gets both without having to know there are two halves.
    func environment(for account: AgentAccount) -> [String: String]

    /// **What every process of this agent needs regardless of which login it runs as — or of
    /// whether it has one at all.**
    ///
    /// Separate from `environment(for:)` because that one takes a non-optional account, and
    /// the launch path has tabs with none: a login deleted between runs launches its shell
    /// with no account variable at all (see `SessionStore.insertSession`). Claude's
    /// hook-event directory belongs here rather than there for exactly that reason — it is
    /// how the agent reports its composer lifecycle, and a tab that reported nothing is a tab
    /// stuck on the legacy screen grammar forever.
    ///
    /// **This is the single expression of those variables, and it must stay single.** The
    /// event directory first shipped set only inside `environment(for:)`, whose sole
    /// production consumer is `ToolRunner` — so no launched session ever received it,
    /// `record.sh` exited on its first line, and the claude half of the hook feature was dead
    /// while every unit test around it passed. `AccountLaunchTests` now asserts this reaches
    /// `Ghostty.SurfaceConfiguration.environmentVariables`.
    var launchEnvironment: [String: String] { get }

    /// What to run, and what to type once it is up, to sign this account in.
    ///
    /// No default: there is no generically-correct answer, and a guessed one would silently
    /// ship a wrong login command for a future agent. Every conformer states its own.
    func loginInvocation(for account: AgentAccount) -> LoginInvocation

    /// The sign-in for an account that must come back as `email` (`AgentAccount.pinnedIdentity`),
    /// with that address handed to the CLI wherever the CLI takes one — so the browser page opens
    /// on the right login instead of on whoever the browser last used. Checked against each CLI's
    /// own `--help` (2026-11-13): `claude auth login --email <email>` pre-populates the address;
    /// `codex login` and `grok login` have no such option, so they take the default below and the
    /// sheet tells the user which address to choose. A nil `email` is `loginInvocation(for:)`.
    func loginInvocation(for account: AgentAccount, expecting email: String?) -> LoginInvocation

    /// **How a message is typed into this agent's live terminal — or `nil`, which IS the
    /// refusal.**
    ///
    /// Everything `SessionStore` types into a running TUI goes through here: a phone's
    /// message (`submitPrompt`), `/rename <name>` (`flushPendingRename`), and a restore's
    /// "Keep going". All of them are text at a pty whose input box this build has to be able
    /// to find, and an agent whose box it cannot find is refused all three at one site —
    /// `inject` — because that is the single funnel all three pass through.
    ///
    /// **`nil` rather than a `Bool` beside a body, so the refusal is stated once.** A
    /// predicate and an implementation are two statements of one fact and they drift; a
    /// missing object cannot disagree with itself about whether it is missing.
    ///
    /// **Widening this back out is not the cautious move.** Nothing codex has goes through
    /// the funnel: `sendToShell` types resume commands and `initialInput` directly at the pty
    /// and never touches it, and `CodexAdapter.loginInvocation` has `inject: nil`, so no
    /// codex sign-in text is ever queued either.
    ///
    /// Read through `AgentID.textChannel` below, which is what the store consults.
    static var textChannel: AgentTextChannel? { get }

    /// **How this agent's two-stage rename modal is driven at the pty — or `nil`, the
    /// refusal `ClaudeAdapter` states because it has no second stage to drive.**
    ///
    /// A separate capability from `textChannel` rather than a case inside `submit`, because
    /// codex's `/rename` is a MODAL with two submissions — `/rename`⏎ opens it, `<name>`⏎
    /// commits it — and needs a read in between to confirm the modal actually opened before
    /// the name is typed into it. `submit`'s shape has no room for that: one `text` parameter
    /// and one submission cannot carry a gate that depends on what the second submission
    /// reads off screen. See `AgentRenameTyping`'s doc comment for the rest of that reasoning.
    ///
    /// Read through `AgentID.renameTyping` below, which is what the store consults.
    static var renameTyping: AgentRenameTyping? { get }

    /// **How a select-list dialog this agent has raised is driven — or `nil`, the refusal.**
    ///
    /// Split from `textChannel` because the two are genuinely different channels and an
    /// agent can have one without the other. Driving a dialog needs no input box and no kill
    /// ring: it is arrows counted against a screen grammar, a Return, and an Escape that
    /// reads nothing at all. Codex is exactly that case — its approval list fits
    /// `ChoiceDialog`'s model more closely than claude's own does, while its composer still
    /// has no answer to `inject`'s draft dance.
    ///
    /// Read through `AgentID.dialogDriver` below.
    static var dialogDriver: AgentDialogDriver? { get }

    /// **How a turn this agent lost to an API failure is revived — or `nil`, the refusal.**
    ///
    /// A capability rather than a flag on the error, because the vocabulary is each agent's
    /// own: claude ships a transience predicate in its transcript record, codex ships a
    /// `codex_error_info` variant name and nothing else. Both answers are allowlists here —
    /// an unrecognised kind never retries — so an agent growing a new error kind cannot
    /// start typing into a terminal unattended. A `nil` is the refusal, exactly as it is for
    /// `textChannel`: an agent added later retries nothing until someone builds and tests
    /// its classifier against captured records.
    ///
    /// Read through `AgentID.turnRecovery` below.
    static var turnRecovery: AgentTurnRecovery? { get }

    /// **Whether this agent's conversation identity is a round trip that can fail, rather
    /// than a local mint.**
    ///
    /// Claude chooses the id itself and cannot be wrong about it. Codex is *told* one, by an
    /// app-server that has to be running to tell it, and can be told that the conversation
    /// the store held a pin for no longer exists.
    ///
    /// Three sites ask it, and they are the same question seen from two ends. `createSession`
    /// asks whether making a tab needs the `async` negotiation at all — an agent that mints
    /// locally takes the synchronous path and never spawns anything. `restore` and
    /// `reinsertClosed` ask whether the resume text must be DEFERRED until identity has been
    /// settled against the agent: `binding(for:)` is a pure read of the pin and cannot tell a
    /// conversation that still exists from one deleted between launches, so typing `codex
    /// resume <gone>` would open the tab onto an error instead of a session. Claude needs
    /// none of it, because its resume command carries its own fallback.
    ///
    /// No default, for the reason `loginInvocation` has none: `false` is claude's answer, and
    /// an agent that inherited it silently would have its identity treated as unfailable.
    static var negotiatesIdentity: Bool { get }

    /// **Whether something has to be RUNNING before `prepare`/`rebind` can be called.**
    ///
    /// Claude: nothing — its adapter is a pure function of paths. Codex: a probed binary, a
    /// spawned `codex app-server` and a completed handshake, per account.
    ///
    /// A predicate rather than the proposal's `func prepareRuntime() async throws`, and
    /// deliberately so. The *doing* is `SessionStore.startCodex`, and it is the store's by
    /// ownership rather than by accident: it memoizes one in-flight handshake per account in
    /// `codexHandshake`, builds through `makeCodexStackIfNeeded`, and tears the stack back
    /// down through `stopCodex(account:expected:)` on failure. A `CodexAdapter` is a value
    /// *produced by* one of those stacks, so moving the start onto it would mean moving the
    /// per-account stack registry onto the thing the registry hands out. That is an inversion,
    /// not a move — and this member is what the nine name checks needed either way.
    static var needsRuntimeStart: Bool { get }

    /// **Whether an external per-account status registry describes this agent's tabs.**
    ///
    /// Claude writes one file per session into `<home>/sessions` and `SessionStatusWatcher`
    /// scans it; codex reports through its app-server and has no such directory at all. Three
    /// sites ask: two decide whether to start an account's registry watcher, and one decides
    /// whether a registry tick may rebuild a tab's status — a scan that lists `claude`
    /// processes can neither confirm nor refute a codex thread, so rebuilding blindly would
    /// erase a codex tab's status on every tick.
    ///
    /// **A Bool rather than the proposal's `observationRoots(for:) -> [ObservationRoot]`, and
    /// this is the open question that proposal flagged, answered from inside the code.** The
    /// roots themselves cannot live here: `SessionStore.statusRoot(forAccount:)`,
    /// `transcriptsRoot(forAccount:)` and `codexIndexURL(for:)` each begin with a nil check
    /// on a store-owned override, and the property that makes a fixture run safe is that the
    /// override wins for EVERY account from ONE place (`AccountObservationRootTests`). An
    /// adapter answering with roots would either duplicate that check or lose it. And none of
    /// the three sites wants a list — each wants a yes or no, and would immediately
    /// destructure any list back into the call the store already makes. A type constructed
    /// only to be taken apart again has no reader.
    static var hasStatusRegistry: Bool { get }

    // ─── Pure mappings and namings. `nonisolated`, because none of them touches actor
    //     state and three of them are reached from off the main actor: `TimelineReader` is
    //     `Sendable` and parses a page on a background queue, and `AccountDirectory` is
    //     reached from preference migration before any store exists. ───

    /// **A legal conversation name for THIS agent's rename channel.**
    ///
    /// Neither agent strips shell metacharacters. Claude's rename used to, because an
    /// injected `/rename <name>` could in theory reach a bare shell rather than a live
    /// claude — but `SessionStore.inject` now gates on a rule-sandwiched composer box
    /// actually being on screen (see `ClaudeTextChannel`), a bare shell never draws that, and
    /// with the gate load-bearing the strip only cost the user their punctuation. Codex's
    /// rename travels TWO channels and neither one is a shell: `CodexAdapter.renameTyping`
    /// types `/rename`, then the name, at a pty (`CodexTextChannel.submitRename`), and
    /// `SessionStore` separately sends `thread/name/set`, which is what actually commits the
    /// thread. **A pty is not a shell** — the typing lands in a rename modal codex itself
    /// drew, and when it cannot read that modal `submitRename` escapes rather than typing **the
    /// name** (the fixed `/rename` literal has gone out by then; what the guard withholds is the
    /// user-supplied string, the only part a strip would ever have touched) — so a strip there
    /// never protected anything either; it only mangled the title.
    /// Both converge on `AgentTitle.sanitized` with an empty forbidden set; see its own doc
    /// comment.
    ///
    /// Control characters ARE stripped for EVERY agent — `AgentTitle.sanitized`, which holds
    /// the half both agents share — so a newline still cannot be smuggled into either agent's
    /// modal. Do not reintroduce a shell-metacharacter strip for either agent: the hazard it
    /// guarded against is a name reaching a **shell prompt**, and for claude that is closed by
    /// the injection gate above rather than by this function, while for codex the name never
    /// had a shell to reach. Typing at a pty is not the hazard; typing at a *shell* is.
    nonisolated static func sanitizedTitle(_ raw: String) -> String?

    /// **A conversation's own name, read out of its transcript** — for a tab that repointed
    /// at a conversation this app did not start.
    ///
    /// Claude: `ConversationTitle.resolve`, which mirrors what `claude`'s own `/resume`
    /// picker shows. Codex: `nil`, and that is an answer rather than a gap — a codex thread's
    /// name lives in `session_index.jsonl` and reaches the store through `CodexNameWatcher`,
    /// never out of the rollout. Handing a codex rollout to claude's JSONL parser is exactly
    /// what the store used to do by default.
    nonisolated static func title(fromTranscriptAt url: URL) -> String?

    /// **One line of this agent's transcript, as timeline items.**
    ///
    /// The pattern the rest of this protocol was written to match rather than a site that
    /// needed fixing: two pure functions with one signature, tested from captured fixtures,
    /// refusing rather than guessing. All that moves is where the switch lives.
    nonisolated static func timelineItems(inLine line: String, at offset: Int) -> [TimelineItem]

    /// **The file whose presence marks a directory as one of this agent's homes**, and what
    /// that file says about who is signed in.
    ///
    /// Identity is display-only, so a wrong answer must degrade to "no answer" — never to a
    /// plausible-looking wrong email next to a real account.
    nonisolated static var homeMarkerFile: String { get }
    nonisolated static func identity(fromHomeData data: Data) -> AccountIdentity?

    /// **How this agent's transcript says what it is blocked on — or `nil`, the refusal.**
    ///
    /// The third capability object, and the other half of `dialogDriver`. Driving a dialog
    /// needs a screen grammar; knowing *which* dialog is on screen needs a transcript
    /// grammar, and an agent can have either without the other. Codex is exactly that case:
    /// its approval list is drivable, and it writes nothing to its rollout when that list
    /// goes up (`CodexEventMapper`), so there is no record to find and no call id for a
    /// phone's tap to be checked against.
    ///
    /// **An object rather than a method returning `nil`, for the same reason the other two
    /// are.** A method's `nil` would mean both "no dialog is open" and "this agent has no
    /// derivation", and those are different sentences on a phone — `prompt_changed` versus
    /// `unsupported_agent`. It also lets `PromptService` refuse before reading the file.
    static var openPromptReader: AgentOpenPromptReader? { get }

    /// **How this agent's history becomes searchable — or `nil`, the refusal.**
    ///
    /// The fourth capability object, and one of the two that are not `@MainActor` (with
    /// `AgentOpenPromptReader`) — see `AgentSearchCorpus`'s own doc comment for why. `nil` means this agent contributes
    /// nothing to ⌘K, which is an answer the overlay can state rather than a gap that reads
    /// as "you have no conversations here".
    ///
    /// Deliberately has NO default implementation. The defaults in this file exist for
    /// members with a genuine majority answer (`rebind`, `environment`); this has none, and a
    /// silent default is how a third agent would ship looking searchable and finding nothing.
    static var searchCorpus: AgentSearchCorpus? { get }

    /// **How this agent's cloud-hosted sessions are listed and read — or `nil`, the refusal for
    /// an agent with no cloud.** Consulted by the ⌘K cloud-session index, reached through
    /// `AgentID.cloudCatalog`.
    ///
    /// No default, for `searchCorpus`'s reason: `nil` is a real answer most agents give, and an
    /// agent added later should have to say which side of it it is on.
    static var cloudCatalog: AgentCloudCatalog? { get }

    /// **The key that stops this agent's running turn** — or cancels the dialog it is blocked on.
    /// Escape for claude and codex; grok ignores Escape for both and takes Ctrl+C.
    static var interruptKey: AgentInterruptKey { get }

    /// **How this agent answers a dialog over its own API, by the request's id — or `nil`, the
    /// refusal that leaves the keystroke paths (`dialogDriver`, `AgentKeyedDialogDriver`) as the
    /// only ones.**
    ///
    /// The one capability that never touches the screen. Claude, codex, grok and gemini can
    /// only be answered the way a person answers them — keys counted against a screen grammar —
    /// so every answer there is interlocked against a re-read of the viewport. OpenCode exposes
    /// the request itself (`permission.asked`, `question.asked`, each with an id) and an
    /// endpoint that resolves it, so an answer names the exact request it means and cannot land
    /// on the wrong row, because there are no rows.
    ///
    /// **Consulted BEFORE `dialogDriver`, and that order is the point.** A drive the screen
    /// confuses refuses, but a reply to a request that is no longer pending simply fails on the
    /// server. `SessionStore.answerPrompt` and `abortPrompt` take this path when it exists.
    ///
    /// No default, for `searchCorpus`'s reason: `nil` is a real answer most agents give, and an
    /// agent added later should have to say which side of it it is on.
    static var promptResponder: AgentPromptResponder? { get }

    /// **How this agent's folder-trust screen is read off the terminal — or `nil`, the agent
    /// has none this build can read.** See `AgentTrustScreen`. Defaulted to `nil` below: an
    /// agent opts in by stating its grammar.
    static var trustScreen: AgentTrustScreen? { get }
}

/// **Who a channel is acting for.** The adapter instance that owns the tab's agent (its account,
/// its server), and where that tab is working right now.
///
/// Exists because `AgentTextChannel` and `AgentDialogDriver` are static, screen-only objects —
/// "nothing either channel does reads adapter state" holds for every agent whose channel is
/// keystrokes. It does not hold for an agent whose channel is a request to its own server: that
/// request has to name a conversation and reach the right account's process. The store is the
/// only place that knows both, so it hands them over rather than each channel growing a
/// registry of its own.
@MainActor
struct AgentTarget {
    let adapter: any AgentAdapter
    let location: AgentLocation
}

/// **A tab's terminal, addressed.** Forwards every keystroke and read to the real surface, and
/// carries the `AgentTarget` alongside it.
///
/// A decorator rather than a new parameter on `AgentTextChannel.submit`, so the screen-driven
/// conformers — and the tests that drive them with a fake injector — are untouched: they never
/// look past the `TextInjecting` they are handed, and this IS one. A channel that needs the
/// address (`OpenCodeTextChannel`) asks for it by type, and refuses when it is missing rather
/// than guessing a tab.
@MainActor
final class TargetedInjector: TextInjecting {
    let base: TextInjecting
    let target: AgentTarget

    init(base: TextInjecting, target: AgentTarget) {
        self.base = base
        self.target = target
    }

    func sendText(_ text: String) { base.sendText(text) }
    func sendReturn() { base.sendReturn() }
    func sendKillLine() { base.sendKillLine() }
    func sendYank() { base.sendYank() }
    func sendArrowDown() { base.sendArrowDown() }
    func sendArrowUp() { base.sendArrowUp() }
    func sendTab() { base.sendTab() }
    func sendEscape() { base.sendEscape() }
    func sendCharacterKey(_ character: Character) { base.sendCharacterKey(character) }
    func sendControlKey(_ letter: Character) { base.sendControlKey(letter) }
    func readViewport() -> String? { base.readViewport() }
}

/// Answering an agent's dialog by the id of the request it raised. See
/// `AgentAdapter.promptResponder`.
///
/// Synchronous in shape and asynchronous in effect, for `answerPrompt`'s reason: the store
/// answers a phone with a dispatch verdict NOW, and the agent's own record of the reply — the
/// `*.replied` event, the mirror line — is what tells the phone it landed. Everything that can
/// be checked without the network (the answer fits the open prompt, the labels match the Mac's
/// own copy) is checked before this returns; a `false` means nothing was sent.
@MainActor
protocol AgentPromptResponder {
    func answer(_ open: OpenPrompt, with answer: PromptAnswer, for target: AgentTarget) -> Bool

    /// Refuse whatever this tab's agent is blocked on, with no prompt in hand — the
    /// counterpart of `AgentDialogDriver.deny` for `abortPrompt`, which exists precisely for a
    /// dialog this Mac cannot name.
    func abort(for target: AgentTarget)

    /// Stop this tab's running turn over the agent's own API, or `false` to leave it to
    /// `AgentAdapter.interruptKey`. `SessionStore.interruptSession` asks this first.
    func interruptTurn(for target: AgentTarget) -> Bool
}

extension AgentPromptResponder {
    func interruptTurn(for target: AgentTarget) -> Bool { false }
}

/// How `SessionStore.interruptTurn` stops a turn. A stated key rather than a method so the store
/// keeps the one injector call site.
enum AgentInterruptKey: Equatable, Sendable {
    case escape
    case controlC
}

/// Deriving what an agent is blocked on from a window of its transcript.
///
/// A window rather than the whole file because an agent cannot proceed past a dialog, so the
/// open call is always among the last *conversational* records; a few rather than one so that
/// a result for an *earlier* call is inside the window and cannot make an already-answered call
/// look open — the only way this can be wrong in the dangerous direction. **A conformer must
/// not treat "nothing found in this window" as proof there is no open call**, though — an agent
/// can interleave non-conversational bookkeeping records into the same transcript file (Claude
/// Code does; see `ClaudeOpenCall`'s own doc comment), and a run of those can crowd a real
/// dialog out of a small window even though the transcript holds more history above it. The
/// caller (`PromptService.openPrompt(inSession:)`) is what widens the window when that happens;
/// this protocol's `openPrompt(inTranscriptTail:activity:)` stays a pure, single-window
/// derivation and returns `nil` for "not in this window", not "does not exist".
///
/// **`Sendable` and not `@MainActor`**, because `PromptService` runs a widened read on a
/// background queue: on a transcript with no open call that read is a scan of up to 8MB, and
/// on the main actor it pinned Flight Deck at 112% CPU. A conformer is a pure function of its
/// arguments, so this costs it nothing.
protocol AgentOpenPromptReader: Sendable {
    func openPrompt(inTranscriptTail lines: [SourceLine], activity: SessionActivity?) -> OpenPrompt?

    /// The same derivation, told which transcript the lines came from. What `PromptService`
    /// calls. The default ignores the path and is `openPrompt(inTranscriptTail:activity:)`;
    /// gemini overrides it because agy never writes a WAITING step to its transcript, so the
    /// open call has to be read from the conversation's step store, which only the path names.
    func openPrompt(inTranscriptAt url: URL, tail lines: [SourceLine], activity: SessionActivity?) -> OpenPrompt?

    /// Where this agent writes its background subagents' transcripts for the conversation in
    /// `transcript`, or nil if it has none.
    ///
    /// **A dialog can be on screen with its call in one of these files and not in the tab's
    /// own transcript.** claude draws a background subagent's permission dialog in the parent's
    /// TUI and sets the parent `waiting`, but writes the `tool_use` to the subagent's file.
    /// `PromptService` looks here so it does not report such a tab as having nothing open.
    /// No default: an agent that has subagents and answers nil would bring that bug back.
    func subagentTranscripts(for transcript: URL) -> URL?

    /// The open call at the end of a window of one of those subagent files, read as `waiting`.
    /// Separate from `openPrompt(inTranscriptTail:activity:)` because claude marks every
    /// record in a subagent's file as a sidechain, which the main-transcript reading skips.
    func openPrompt(inSubagentTail lines: [SourceLine]) -> OpenPrompt?

    /// Whether the open call is a RECORD in the transcript the timeline feed serves — so a
    /// client holding that feed can derive the dialog itself (`OpenPrompt.find`).
    ///
    /// **Two consequences, and both follow from the one fact.**
    ///
    /// - **What goes on the wire.** `true` and the phone derives the dialog from its own copy of
    ///   the transcript; only the call id travels. `false` and there is nothing in the phone's
    ///   copy to derive from, so the Mac sends its own derivation (`WireOpenPrompt`) — without
    ///   it the phone draws "Waiting for you" over a dialog it has no card for.
    /// - **What `PromptService` may cache and widen.** Its stamp-keyed cache is sound only
    ///   because a new dialog is an append that moves the transcript's stamp; its widen loop
    ///   exists only to look past bookkeeping lines for a record. Neither holds for a reader
    ///   whose dialog is not in the transcript, so `false` reads fresh every time and never
    ///   widens — a superseded dialog with an unchanged transcript would otherwise be served
    ///   from the cache, and a nil answer would scan the whole transcript every tick for a
    ///   record that cannot be there.
    ///
    /// **No default.** There is no majority answer that is safe to inherit: a reader that took
    /// `true` without earning it ships an agent whose phone card never appears, and one that
    /// took `false` sends dialog text for an agent whose phone already derives it.
    var transcriptCarriesOpenPrompt: Bool { get }

    /// The file holding subagent `agent`'s transcript, or nil for an id this agent never
    /// minted. `agent` came off the wire, so the id is validated here before any path is built
    /// from it. The default is claude's layout, `subagentTranscripts(for:)/agent-<id>.jsonl`;
    /// grok keeps each subagent in a session directory of its own (`GrokOpenPromptReader`).
    func subagentTranscript(for transcript: URL, agent: String) -> URL?

    /// The subagent whose file holds `open`, when `openPrompt(inTranscriptAt:…)` derived it
    /// from one rather than from the tab's own transcript — so the phone can read that file for
    /// the card. The default is nil: claude's attribution comes from its hook log instead
    /// (`PromptService.attributingSubagents`).
    func owningSubagent(of open: OpenPrompt, inTranscriptAt url: URL) -> String?

    /// Subagent `agent`'s open dialog, when this reader can tell on its own that it IS a dialog
    /// and not a running tool — what claude needs its hook log to say. Nil by default, which
    /// leaves `PromptService.answer` on the hook-log path.
    func vouchedSubagentPrompt(inTranscriptAt url: URL, agent: String) -> OpenPrompt?

    /// Whatever else, beside the transcript itself, the derivation read — as a value that
    /// changes when that input does. `PromptService` keys its cache on the transcript's stamp
    /// AND this, so a reader that also reads other files (grok: its running subagents' events,
    /// where a child's next card can appear without the parent's transcript moving) is never
    /// served a superseded call. Nil by default: the transcript is the only input.
    func auxiliaryStamp(forTranscriptAt url: URL) -> String?

    /// The open call `named` in a window of a subagent's file, or nil if that call is answered
    /// or not in the window. The hook log names the dialog on screen; when a subagent made
    /// several calls that each need permission, the newest open call is queued behind it and
    /// not on screen (see `DialogAttribution`). The default accepts the newest open call only
    /// when it is the named one, which is the reading before this existed.
    func openPrompt(inSubagentTail lines: [SourceLine], named: String) -> OpenPrompt?

    /// The same, for a window of the tab's own transcript.
    func openPrompt(inTranscriptTail lines: [SourceLine], named: String) -> OpenPrompt?

    /// Every call the permission dialog `open` may be showing, each with its whole input, for a
    /// caller that answers without a person looking (`GuideGate`).
    ///
    /// **More than one, where the dialog is answered by keys.** `open` is the newest open call,
    /// and an agent that raised several at once may be showing another: approving on the strength
    /// of the newest would press Yes on a card nobody judged.
    ///
    /// Empty means the calls cannot be read, and the dialog is the person's. That is the default,
    /// so an agent is never answered for by inheriting this. Nil means `lines` starts too late to
    /// hold them all, and the caller should read further back.
    func pendingCalls(for open: OpenPrompt, inTranscriptAt url: URL, tail lines: [SourceLine]) -> [PendingToolCall]?
}

extension AgentOpenPromptReader {
    func openPrompt(inSubagentTail lines: [SourceLine], named: String) -> OpenPrompt? {
        openPrompt(inSubagentTail: lines).flatMap { $0.callID == named ? $0 : nil }
    }

    func openPrompt(inTranscriptTail lines: [SourceLine], named: String) -> OpenPrompt? {
        openPrompt(inTranscriptTail: lines, activity: .waiting).flatMap { $0.callID == named ? $0 : nil }
    }

    func openPrompt(inTranscriptAt url: URL, tail lines: [SourceLine], activity: SessionActivity?) -> OpenPrompt? {
        openPrompt(inTranscriptTail: lines, activity: activity)
    }

    func subagentTranscript(for transcript: URL, agent: String) -> URL? {
        guard SubagentID.isValid(agent), let dir = subagentTranscripts(for: transcript) else { return nil }
        return dir.appendingPathComponent("agent-\(agent).jsonl")
    }

    func owningSubagent(of open: OpenPrompt, inTranscriptAt url: URL) -> String? { nil }

    func vouchedSubagentPrompt(inTranscriptAt url: URL, agent: String) -> OpenPrompt? { nil }

    func auxiliaryStamp(forTranscriptAt url: URL) -> String? { nil }

    func pendingCalls(for open: OpenPrompt, inTranscriptAt url: URL, tail lines: [SourceLine]) -> [PendingToolCall]? { [] }
}

/// **Typing a message into a live agent and submitting it.**
///
/// The body of `SessionStore.inject`, moved out from under the store so that "which screen
/// grammar" is the adapter's answer rather than a claude-shaped default reached by callers
/// carrying no agent at all.
///
/// **There is deliberately no `readiness(viewport:)` member.** A channel that could report
/// `.ready(draft:)` would be claiming to tell a real draft from a placeholder hint, and
/// `InputBar`'s own doc records that it cannot: Claude Code renders the hint in exactly the
/// shape of a draft and the two differ only in colour, which `ghostty_surface_read_text` does
/// not return. The safe reading is the kill itself — kill, then compare `content` before and
/// after — so the whole dance stays inside one call rather than being split across a question
/// that would have to guess.
@MainActor
protocol AgentTextChannel {
    /// Whether this agent's input box is on screen AND empty right now.
    ///
    /// **Diagnostic only — nothing gates typing on this.** Injection is gated on presence
    /// (`hasComposerBox`, or `isKnownNonComposer` once the agent has reported itself live —
    /// see `SessionStore.injectionGate`), and `submit()` decides empty-vs-draft by killing and
    /// comparing, so this member no longer sits on the typing path. Its sole caller is the
    /// `composer=` field of `promptTypingComposerState`'s log string. It answers `false` for a
    /// box that cannot be read or that holds anything other than the queued-messages hint.
    func isComposerEmpty(_ injector: TextInjecting) -> Bool

    /// Whether this agent's own composer is genuinely on screen right now — as opposed to a
    /// dialog, a bare shell, or a screen this build cannot read.
    ///
    /// **This is what `SessionStore.injectionGate` asks of a tab whose agent has not reported
    /// its lifecycle** — `ComposerReadiness.unknown`: a session restored from an older build,
    /// one whose hook plugin never loaded, one in a folder claude does not trust. It replaced
    /// the status-file activity check, which said nothing about what was actually on screen:
    /// `.busy` and `.idle` both draw the composer, a `.waiting` dialog draws something that
    /// only looks like it, and a pre-boot bare shell draws neither. Each agent answers this
    /// from its own screen grammar — see `ClaudeTextChannel`'s rule-sandwich and
    /// `CodexTextChannel`'s footer check — so the gate stays correct without `SessionStore`
    /// knowing either one.
    ///
    /// A tab that HAS reported `.live` is gated on `isKnownNonComposer` below instead, because
    /// this predicate's failure direction is the wrong one to stand alone on: it must
    /// recognise a composer, so an agent that restyles one stops accepting injection
    /// altogether. This stays the fallback precisely because "unsure" answering `false` is the
    /// safe reading when nothing else has vouched for the session.
    ///
    /// Presence only, never emptiness: a box that is on screen but holds a draft still answers
    /// `true` here, because `submit`'s kill-and-compare is what decides whether that draft can
    /// be preserved.
    func hasComposerBox(_ injector: TextInjecting) -> Bool

    /// Whether the screen positively shows a dialog covering this agent's composer.
    ///
    /// **The inversion of `hasComposerBox`, and that is the point.** A predicate that must
    /// recognise a *composer* fails closed when the rendering drifts: injection stops
    /// working on a claude or codex update, silently, in production. A predicate that only
    /// fires on a positively-recognised *dialog* fails open instead — an unfamiliar
    /// composer variant still gets typed into. So **unsure answers `false`**, including when
    /// the screen cannot be read at all.
    ///
    /// It is nevertheless load-bearing rather than a backstop, and it is the ONLY defence
    /// against a dialog: hook lifecycle events answer "is this session booted and alive", not
    /// "what is on screen". Probing established that denying a permission prompt with Esc
    /// fires no hook whatsoever, and that claude raises select-list dialogs of its own right
    /// after `Stop` — so the event stream cannot cover either case, and a dialog this misses
    /// is a dialog Flight Deck types into.
    ///
    /// **No protocol-extension default, for the reason `allowRow` gives below.** A defaulted
    /// `false` reads as "this agent never raises a dialog", which is true of no agent; a new
    /// conformer would inherit it and ship with the veto silently disabled. Every conformer
    /// states its own rule, proved against that agent's own captured screens — see
    /// `ClaudeDialogVetoTests` and `CodexDialogVetoTests` — and the compiler catches one that
    /// forgets.
    func isKnownNonComposer(_ injector: TextInjecting) -> Bool

    /// The text sitting unsent in this agent's composer, read off the screen without touching
    /// it: `""` for an empty box (the agent's own placeholder counts as empty), nil when no
    /// composer this conformer recognises is on screen.
    ///
    /// **What it is for: carrying a draft across a process restart.** A smart-sleep thaw that
    /// rolls a conversation onto another account kills the frozen agent and resumes the
    /// conversation in a new one (`SessionStore.rollOver`); the kill ring every `submit` relies
    /// on dies with the old process, so the draft has to be read as text before the freeze
    /// (`SessionStore.agentFroze`) and pasted into the new composer afterwards. nil there
    /// means "could not tell", and the store refuses the rollover rather than risk the draft.
    ///
    /// Where the screen cannot tell a wrapped row from a typed line break (claude, agy,
    /// OpenCode), rows are joined with a space: each word-wraps its composer, so a wrap is a
    /// space far more often than a newline the user typed, and a paste that gains a space beats
    /// one that gains a line break in mid-sentence. grok's reader keeps its own row rule.
    ///
    /// No default, for the reason `isKnownNonComposer` has none: `""` would read as "this agent
    /// never holds a draft", and a new conformer would silently lose every one.
    func draft(_ injector: TextInjecting) -> String?

    /// Type `text` and submit it, preserving whatever draft was there — or refuse.
    ///
    /// Returns false having sent nothing. Returns true and then runs `onFinished` EXACTLY ONCE
    /// — on every path, including a request superseded mid-repaint. `onFinished(true)` means
    /// the text was submitted; `onFinished(false)` means it never was, and the conformer has
    /// unwound cleanly instead, putting back any draft its probe killed.
    ///
    /// **`settle` may be called more than once — once per repaint the conformer must wait
    /// through — and it is `onFinished` that carries that one-shot guarantee, exactly as it
    /// does for `AgentRenameTyping.submitRename`.** A single settle was once the whole
    /// contract, and `ClaudeTextChannel` still only ever needs the one; `CodexTextChannel`
    /// needs a second, later hop so its Return is never issued in the same settle as the text
    /// before it — codex paste-detects that burst and inserts a newline instead of submitting
    /// (see `CodexTextChannel.submit`'s doc comment).
    ///
    /// **The `Bool` is not decoration, and the two halves of what the caller does with it are
    /// not the same condition.** `SessionStore` marks the tab mid-injection before calling and
    /// releases that mark in `onFinished` regardless of the outcome, because a channel that
    /// returned `true` and then finished without saying so would leave the tab refusing every
    /// later injection — renames and phone prompts alike — for the life of the process. That
    /// was a live defect on both conformers' superseded paths, not a hypothetical. But the
    /// caller's *pending entry* may only be retired on `true`: when a rename is superseded,
    /// the entry already holds the NEWER name, so retiring it would silently drop the
    /// replacement. Release is unconditional; retirement is not.
    ///
    /// `stillWanted` is re-checked after the first settle delay, because the request can be
    /// replaced or cancelled while the agent repaints.
    func submit(
        _ text: String,
        into injector: TextInjecting,
        settle: @escaping (@escaping () -> Void) -> Void,
        stillWanted: @escaping @MainActor () -> Bool,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) -> Bool

    /// Whether `submit` reaches this agent through its own server rather than through the
    /// terminal, for this addressed injector. When it does, `SessionStore.injectionGate` asks
    /// the screen nothing: no keystroke is sent, so a composer the screen grammar cannot read
    /// is no reason to refuse, and refusing on it is how a codex tab went deaf for hours.
    func deliversOffScreen(_ injector: TextInjecting) -> Bool
}

extension AgentTextChannel {
    func deliversOffScreen(_ injector: TextInjecting) -> Bool { false }
}

/// **The second stage of a rename that cannot be said in one shot.**
///
/// `AgentTextChannel.submit` types one message and submits it, and its guarantee already
/// rides on `onFinished` rather than on a settle count: `CodexTextChannel.submit` needs two
/// hops of its own, so its Return is never issued in the same settle as the text before it
/// (see that type's doc comment), and `SessionStore` releases its `injecting` mark inside
/// whichever `onFinished` the channel is handed — never inside a settle — so "returns `true`"
/// and "settles" do not have to name the same moment.
///
/// Codex's `/rename` pushes that further: it is a MODAL with two submissions — `/rename`⏎
/// opens it, `<name>`⏎ commits it — so there are two screen repaints to wait through, plus a
/// read in between to confirm the modal actually opened before the name is typed into it.
/// `submit`'s shape has no room for that: one `text` parameter and one submission cannot
/// carry a gate that depends on what the second submission reads off screen.
///
/// So this protocol carries the same guarantee `submit` does, on the same terms: `settle`
/// may be called any number of times — once per stage that needs the terminal to catch up —
/// and it is **`onFinished`** that fires exactly once on every path (success, a refused
/// modal, or cancellation), which is the caller's cue that it may finally release its mark.
@MainActor
protocol AgentRenameTyping {
    /// Returns false having sent nothing. Returns true and then runs `onFinished` EXACTLY ONCE —
    /// on every path, including cancellation and a refused modal. `settle` may be called any
    /// number of times. `onFinished(true)` means the name was submitted.
    ///
    /// The exactly-once guarantee is the conformer's to keep, but it is conditional on the
    /// caller: it holds only if `settle`'s own closure argument is invoked exactly once per
    /// call. A `settle` that drops a call leaves `onFinished` unfired and the caller's mark
    /// held forever; a `settle` that fires twice can run a later stage's work twice. Callers
    /// implementing `settle` — most likely once, for the app — must honor that contract for
    /// this guarantee to mean anything.
    func submitRename(
        _ name: String,
        into injector: TextInjecting,
        settle: @escaping (@escaping () -> Void) -> Void,
        stillWanted: @escaping @MainActor () -> Bool,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) -> Bool
}

/// **Driving a select-list dialog the agent has raised.**
///
/// The interlock in front of an irreversible keypress, as `ChoiceDialog` documents it, with
/// the two things that are *not* shared between agents named as members: which row is the
/// plain approval, and how a refusal is delivered.
@MainActor
protocol AgentDialogDriver {
    /// Which row of the select list on screen the cursor is on, or nil when no list can be
    /// read, none is marked, or two are.
    func focusedRow(inViewport viewport: String) -> Int?

    /// The interlock: does row `index` read as `label`? False means refuse — never "count
    /// instead".
    func row(_ index: Int, reads label: String, inViewport viewport: String) -> Bool

    /// **Is a select list on screen at all** — the one screen fact the planned answer drive
    /// checks before each press.
    ///
    /// `AnswerPlan` has already computed every keystroke from the transcript and the reader's
    /// choices, so the drive is a fixed program and the screen's only remaining job is to say
    /// that the program still has something to type into. Deliberately looser than
    /// `focusedRow`: it reads the last marker line and nothing else, so an option's own wrapped
    /// description cannot defeat it — which `focusedRow` does, on
    /// `Fixtures/Claude/question-numbered-description.captured.txt`.
    ///
    /// **The predicate is shared with the injection veto, and the cost of a wrong answer points
    /// the OTHER WAY here.** `ChoiceDialog.hasNumberedRowAtMarker` is written loose on purpose
    /// for `AgentTextChannel.isKnownNonComposer`, where being too strict types a message into a
    /// live dialog and being too loose only refuses an injection somebody can retry. In this
    /// duty the loose direction is the expensive one: a false "yes" — a one-row draft beginning
    /// `1. `, the false positive that doc names and accepts — is a Return fired into a composer
    /// holding somebody's unsent text. Nothing here tightens it, because the screen carries no
    /// attributes that would tell the two apart and the earlier gates (`statuses[id] ==
    /// .waiting`, the transcript's own open prompt) are what actually keep a composer out of
    /// this path. Recorded so that the next person to widen it knows both duties are reading it.
    ///
    /// **No default here either, for `allowRow`'s reason.** Every conformer states its own
    /// agent's marker; a defaulted one would apply claude's grammar to somebody else's screen.
    func hasSelectList(inViewport viewport: String) -> Bool

    /// **The plain-approval row, and it has no default on purpose.**
    ///
    /// Both shipped agents order their approval dialogs the same way — plain yes, then a
    /// DURABLE GRANT, then deny — and both answer `0`. That coincidence is exactly why this
    /// must not be a defaulted constant: an agent that inherited `0` without checking would
    /// be one release away from silently granting "and don't ask again" from a pocket. Every
    /// conformer states its own, proved from that agent's own captured screens, and the
    /// compiler catches one that forgets.
    var allowRow: Int { get }

    /// Whether the list on screen is one of this agent's own QUESTIONS rather than a permission
    /// dialog: `.allow` must press nothing there. A question's first row is an answer nobody
    /// chose. False when unsure, which leaves `.allow` with the checks it already had.
    func showsQuestion(inViewport viewport: String) -> Bool

    /// Refusal with no reading at all — one key event, no viewport parse, no row arithmetic.
    /// It is the path a worried person reaches for from a pocket, and it is deliberately the
    /// one path that cannot be wrong about which row it is on, because it is not on a row.
    ///
    /// Returns whether anything was pressed. Only agy's can say no: its refusal is a row, and it
    /// presses nothing when it cannot find it.
    @discardableResult
    func deny(_ injector: TextInjecting) -> Bool
}

extension AgentDialogDriver {
    /// Defaulted, unlike `allowRow`: a missing answer here adds no keypress, it only fails to
    /// refuse one. Claude is the agent whose permission cards are named by a hook log rather than
    /// by the screen, so it is the one that can be wrong about which dialog is up.
    func showsQuestion(inViewport viewport: String) -> Bool { false }
}

/// Whether a failed turn is worth retrying, and what revives it. See
/// `AgentAdapter.turnRecovery`.
@MainActor
protocol AgentTurnRecovery {
    func retries(_ error: SessionAPIError) -> Bool
    var resumeText: String { get }
}

extension AgentAdapter {
    /// Nothing to settle for an agent whose resume command already carries its own fallback.
    /// Being the default rather than a per-agent override is the point: an agent has to opt
    /// *in* to a round trip on the restore path, which is where the app is slowest and least
    /// able to report a failure.
    func rebind(for session: Session, options: AgentOptions) async throws -> AgentBinding {
        binding(for: session)
    }

    /// The variable's name is the only agent-specific part, and `AgentID` already knows it —
    /// so this default is correct for every agent whose home is selected by one variable, and
    /// an agent that needs more can still override.
    ///
    /// The agent's own `launchEnvironment` is folded in here rather than left to each caller
    /// to remember, and the account wins any collision: the account variable is the one thing
    /// nothing else may repoint (see `PreferencesStore.sessionEnvironment`).
    func environment(for account: AgentAccount) -> [String: String] {
        var environment = launchEnvironment
        if let key = account.agent.homeEnvironmentKey { environment[key] = account.home.path }
        return environment
    }

    /// Escape: what claude and codex both take, verified against each (`interruptTurn`'s own
    /// comment). An agent that does not — grok — states its own.
    static var interruptKey: AgentInterruptKey { .escape }

    static var trustScreen: AgentTrustScreen? { nil }

    /// No CLI option for the address: the plain sign-in. See the requirement's own comment.
    func loginInvocation(for account: AgentAccount, expecting email: String?) -> LoginInvocation {
        loginInvocation(for: account)
    }

    /// Nothing beyond the account binding, for an agent that reports no lifecycle of its own.
    /// Codex takes this default: its readiness comes from rollout evidence on disk, which
    /// needs no variable in the child's environment.
    var launchEnvironment: [String: String] { [:] }
}

/// The capability questions the store asks about an agent it is holding by name.
///
/// A switch rather than a stored table, and a construction table rather than a policy: the
/// *answers* live on the adapters, which is what stops "can this be typed into" from being
/// re-decided at each call site, and the compiler makes a third agent state its own rather
/// than inherit claude's by default.
///
/// **Static, and that is load-bearing — it is why these are properties of `AgentID` rather
/// than methods on an adapter instance.** `SessionStore.adapter(for:)` answers codex out of
/// `makeCodexStackIfNeeded`, so asking an instance would memoize a stack and spin up a
/// runtime just to ask a question. The first caller is `restore`, which must be able to ask
/// about a codex tab before it has built anything for it, and `PromptService` holds only a
/// tab id. Neither can afford that, and neither should have to: a capability is a property
/// of the agent, not of one account's live stack. Nothing either channel does reads adapter
/// state — they read a screen and press keys — so there is nothing an instance would supply.
@MainActor
extension AgentID {
    /// See `AgentAdapter.textChannel`. Consulted at three sites in `SessionStore` —
    /// `restore`'s auto-resume gate, `submitPrompt` and `inject` — so none of them can come
    /// to a different conclusion about one agent.
    var textChannel: AgentTextChannel? {
        switch self {
        case .claude: ClaudeAdapter.textChannel
        case .codex: CodexAdapter.textChannel
        case .grok: GrokAdapter.textChannel
        case .gemini: GeminiAdapter.textChannel
        case .opencode: OpenCodeAdapter.textChannel
        }
    }

    /// See `AgentAdapter.renameTyping`. Consulted by `SessionStore.flushPendingRename`,
    /// alongside `rename`'s `thread/name/set` — which it does not wait for — to type the same
    /// name at the pty that call cannot reach.
    var renameTyping: AgentRenameTyping? {
        switch self {
        case .claude: ClaudeAdapter.renameTyping
        case .codex: CodexAdapter.renameTyping
        case .grok: GrokAdapter.renameTyping
        case .gemini: GeminiAdapter.renameTyping
        case .opencode: OpenCodeAdapter.renameTyping
        }
    }

    /// See `AgentAdapter.dialogDriver`. Consulted by `SessionStore.answerPrompt` and by
    /// `PromptService`, which is the split that stops those two drifting — the property
    /// `PromptService`'s own comment claims and used to fail at.
    var dialogDriver: AgentDialogDriver? {
        switch self {
        case .claude: ClaudeAdapter.dialogDriver
        case .codex: CodexAdapter.dialogDriver
        case .grok: GrokAdapter.dialogDriver
        case .gemini: GeminiAdapter.dialogDriver
        case .opencode: OpenCodeAdapter.dialogDriver
        }
    }

    /// See `AgentAdapter.turnRecovery`. Consulted by `SessionStore`'s arming gate alone, so
    /// the retry loop never learns an agent's name.
    var turnRecovery: AgentTurnRecovery? {
        switch self {
        case .claude: ClaudeAdapter.turnRecovery
        case .codex: CodexAdapter.turnRecovery
        case .grok: GrokAdapter.turnRecovery
        case .gemini: GeminiAdapter.turnRecovery
        case .opencode: OpenCodeAdapter.turnRecovery
        }
    }

    /// See `AgentAdapter.openPromptReader`. Consulted by `PromptService` alone — the store is
    /// handed the derived `OpenPrompt` and never derives one itself.
    var openPromptReader: AgentOpenPromptReader? {
        switch self {
        case .claude: ClaudeAdapter.openPromptReader
        case .codex: CodexAdapter.openPromptReader
        case .grok: GrokAdapter.openPromptReader
        case .gemini: GeminiAdapter.openPromptReader
        case .opencode: OpenCodeAdapter.openPromptReader
        }
    }

    /// See `AgentAdapter.searchCorpus`. Consulted by `SearchIndexBuilder`, reached through
    /// `AppDelegate.startSearch`'s backfill kickoff, which holds no adapter at all — which is
    /// the whole reason the capability hangs off the agent rather than off an instance.
    ///
    /// `nonisolated` unlike its siblings here: `SearchIndexBuilder` calls it directly from
    /// inside its own actor, off the main actor, and the object it returns is `Sendable`.
    nonisolated var searchCorpus: AgentSearchCorpus? {
        switch self {
        case .claude: ClaudeAdapter.searchCorpus
        case .codex: CodexAdapter.searchCorpus
        case .grok: GrokAdapter.searchCorpus
        case .gemini: GeminiAdapter.searchCorpus
        case .opencode: OpenCodeAdapter.searchCorpus
        }
    }

    /// See `AgentAdapter.cloudCatalog`. `nonisolated` for `searchCorpus`'s reason: the index
    /// sync runs off the main actor and the object it returns is `Sendable`.
    nonisolated var cloudCatalog: AgentCloudCatalog? {
        switch self {
        case .claude: ClaudeAdapter.cloudCatalog
        case .codex: CodexAdapter.cloudCatalog
        case .grok: GrokAdapter.cloudCatalog
        case .gemini: GeminiAdapter.cloudCatalog
        case .opencode: OpenCodeAdapter.cloudCatalog
        }
    }

    /// How this agent's conversation is carried into another account's home, or nil when it
    /// cannot be (`AgentConversationTransfer`). Consulted by `SessionStore`'s smart-sleep thaw,
    /// which rolls an idle conversation off a spent account only through this. A static on each
    /// concrete adapter rather than a protocol requirement, so the exhaustive switch here is
    /// what makes a new agent state its own answer.
    var conversationTransfer: AgentConversationTransfer? {
        switch self {
        case .claude: ClaudeAdapter.conversationTransfer
        case .codex: CodexAdapter.conversationTransfer
        case .grok: GrokAdapter.conversationTransfer
        case .gemini: GeminiAdapter.conversationTransfer
        case .opencode: OpenCodeAdapter.conversationTransfer
        }
    }

    /// See `AgentAdapter.negotiatesIdentity`. Consulted by `createSession`, `restore` and
    /// `reinsertClosed`.
    var negotiatesIdentity: Bool {
        switch self {
        case .claude: ClaudeAdapter.negotiatesIdentity
        case .codex: CodexAdapter.negotiatesIdentity
        case .grok: GrokAdapter.negotiatesIdentity
        case .gemini: GeminiAdapter.negotiatesIdentity
        case .opencode: OpenCodeAdapter.negotiatesIdentity
        }
    }

    /// See `AgentAdapter.needsRuntimeStart`. Consulted by `preparedAdapter(for:)`.
    var needsRuntimeStart: Bool {
        switch self {
        case .claude: ClaudeAdapter.needsRuntimeStart
        case .codex: CodexAdapter.needsRuntimeStart
        case .grok: GrokAdapter.needsRuntimeStart
        case .gemini: GeminiAdapter.needsRuntimeStart
        case .opencode: OpenCodeAdapter.needsRuntimeStart
        }
    }

    /// See `AgentAdapter.promptResponder`. Consulted by `SessionStore.answerPrompt`,
    /// `abortPrompt` and `PromptService`, which each take the id-addressed path first.
    var promptResponder: AgentPromptResponder? {
        switch self {
        case .claude: ClaudeAdapter.promptResponder
        case .codex: CodexAdapter.promptResponder
        case .grok: GrokAdapter.promptResponder
        case .gemini: GeminiAdapter.promptResponder
        case .opencode: OpenCodeAdapter.promptResponder
        }
    }

    /// See `AgentAdapter.trustScreen`. Consulted by `SessionStore.trustScreen(for:)`.
    var trustScreen: AgentTrustScreen? {
        switch self {
        case .claude: ClaudeAdapter.trustScreen
        case .codex: CodexAdapter.trustScreen
        case .grok: GrokAdapter.trustScreen
        case .gemini: GeminiAdapter.trustScreen
        case .opencode: OpenCodeAdapter.trustScreen
        }
    }

    /// See `AgentAdapter.interruptKey`. Consulted by `SessionStore.interruptTurn`.
    var interruptKey: AgentInterruptKey {
        switch self {
        case .claude: ClaudeAdapter.interruptKey
        case .codex: CodexAdapter.interruptKey
        case .grok: GrokAdapter.interruptKey
        case .gemini: GeminiAdapter.interruptKey
        case .opencode: OpenCodeAdapter.interruptKey
        }
    }

    /// See `AgentAdapter.hasStatusRegistry`. Consulted by `startStatusWatching()`,
    /// `startWatching(tabID:)` and `applyRegistry`.
    var hasStatusRegistry: Bool {
        switch self {
        case .claude: ClaudeAdapter.hasStatusRegistry
        case .codex: CodexAdapter.hasStatusRegistry
        case .grok: GrokAdapter.hasStatusRegistry
        case .gemini: GeminiAdapter.hasStatusRegistry
        case .opencode: OpenCodeAdapter.hasStatusRegistry
        }
    }
}

/// The pure mappings, read the same way and kept in their own extension because they are
/// **nonisolated**: `TimelineReader` maps a page off the main actor, and `AccountDirectory`
/// answers preference migration before a store exists. Same construction table, same reason
/// — the answers live on the adapters so a third agent states its own.
extension AgentID {
    /// See `AgentAdapter.profile`. The app's way to an agent's headless facet; the planning
    /// runner, which has no adapters, asks `AgentProfiles.profile(for:)` — the same object.
    var profile: any AgentProfile {
        switch self {
        case .claude: ClaudeAdapter.profile
        case .codex: CodexAdapter.profile
        case .grok: GrokAdapter.profile
        case .gemini: GeminiAdapter.profile
        case .opencode: OpenCodeAdapter.profile
        }
    }

    /// See `AgentAdapter.sanitizedTitle`. Consulted by `SessionStore.rename`,
    /// `injectPendingRename` and `applyExternalTitle`.
    func sanitizedTitle(_ raw: String) -> String? {
        switch self {
        case .claude: ClaudeAdapter.sanitizedTitle(raw)
        case .codex: CodexAdapter.sanitizedTitle(raw)
        case .grok: GrokAdapter.sanitizedTitle(raw)
        case .gemini: GeminiAdapter.sanitizedTitle(raw)
        case .opencode: OpenCodeAdapter.sanitizedTitle(raw)
        }
    }

    /// See `AgentAdapter.title(fromTranscriptAt:)`. Consulted by `SessionStore.titleResolver`'s
    /// default, which is what `repin` reaches.
    func title(fromTranscriptAt url: URL) -> String? {
        switch self {
        case .claude: ClaudeAdapter.title(fromTranscriptAt: url)
        case .codex: CodexAdapter.title(fromTranscriptAt: url)
        case .grok: GrokAdapter.title(fromTranscriptAt: url)
        case .gemini: GeminiAdapter.title(fromTranscriptAt: url)
        case .opencode: OpenCodeAdapter.title(fromTranscriptAt: url)
        }
    }

    /// See `AgentAdapter.timelineItems(inLine:at:)`. Consulted by `TimelineReader.page`.
    ///
    /// `sidechain` is true for a line read from a subagent's own file, where every record is
    /// flagged `isSidechain` and claude's mapper would otherwise drop all of them. Kept off the
    /// protocol: only claude has subagent files, and codex ignores it.
    func timelineItems(inLine line: String, at offset: Int, sidechain: Bool = false) -> [TimelineItem] {
        switch self {
        case .claude: ClaudeTimelineMapper.items(inLine: line, at: offset, sidechain: sidechain)
        case .codex: CodexAdapter.timelineItems(inLine: line, at: offset)
        case .grok: GrokAdapter.timelineItems(inLine: line, at: offset)
        case .gemini: GeminiAdapter.timelineItems(inLine: line, at: offset)
        case .opencode: OpenCodeAdapter.timelineItems(inLine: line, at: offset)
        }
    }

    /// See `AgentAdapter.homeMarkerFile`. Consulted by `AccountDirectory`.
    var homeMarkerFile: String {
        switch self {
        case .claude: ClaudeAdapter.homeMarkerFile
        case .codex: CodexAdapter.homeMarkerFile
        case .grok: GrokAdapter.homeMarkerFile
        case .gemini: GeminiAdapter.homeMarkerFile
        case .opencode: OpenCodeAdapter.homeMarkerFile
        }
    }

    func identity(fromHomeData data: Data) -> AccountIdentity? {
        switch self {
        case .claude: ClaudeAdapter.identity(fromHomeData: data)
        case .codex: CodexAdapter.identity(fromHomeData: data)
        case .grok: GrokAdapter.identity(fromHomeData: data)
        case .gemini: GeminiAdapter.identity(fromHomeData: data)
        case .opencode: OpenCodeAdapter.identity(fromHomeData: data)
        }
    }

}

/// How to sign an account in. Two fields rather than one because the two agents differ in
/// shape: codex has a `login` subcommand, claude authenticates inside a running session.
struct LoginInvocation: Equatable, Sendable {
    let command: String
    let inject: String?
}
