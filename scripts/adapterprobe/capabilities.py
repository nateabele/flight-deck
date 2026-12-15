# scripts/adapterprobe/capabilities.py
"""The rows, and how a cell becomes a verdict.

The valuable cell is the one where DECLARED and OBSERVED disagree, so both are carried and the
verdict is derived from the pair rather than asserted by each probe.

`ProbeContext` — the surface every row's `run(ctx, agent)` may call. `run.py` (Task 7)
implements it exactly; a row must never reach for anything not on this list:

    probe(args: list[str], stdin: str = "") -> dict   # runs the probe CLI, parses its JSON
    sandbox: AgentSandbox                              # the live sandbox for this run
    pty(agent: str, cmd: list[str]) -> PtyScreen       # cwd=sandbox.root, env=sandbox.child_env(agent)
    seed_one_turn(agent: str, cid: str) -> None        # full tier only; drives one real turn
    seeded_marker: str                                 # text seed_one_turn guarantees on screen
    versions: dict[str, str]                           # {"codex": ..., "claude": ...}

`ctx.sandbox` is itself on that list, so a row is free to read `ctx.sandbox.root`,
`ctx.sandbox.claude_home` / `.codex_home` and `ctx.sandbox.env(agent)` — those are the sandbox's
own public surface (Task 2), not a fourth thing bolted on. Rows also read a handful of
checked-in fixtures directly (plain `open()`), the same corpus `test_grammars.py` already reads
from — that keeps "cheap" rows free of any live agent, per the design's §3.5 corpus rule.

The guide hook rows are the exception to `ctx.probe` and `ctx.sandbox`: they call
`hookprobe.probe(agent)` directly. `hookprobe` builds its own scratch home, runs the agent under
`sandbox-exec` with real homes and the keychain refused, and strips the copied login's refresh token,
because a hook has to be observed in one real model turn and that turn must not be able to sign the
user out. The `ctx` sandbox does not give that confinement. One turn answers both the preToolUse and
the stop row, so `_hook_report` runs it once per agent and the second row reads the first one's report.
"""
import json
import os
import re
import shutil
import time
import uuid
from collections import namedtuple

import hookprobe

Row = namedtuple("Row", "key group agents tier flags run kind")
Row.__new__.__defaults__ = ("capability",)   # every row is a "capability" claim unless marked
Observation = namedtuple("Observation", "declared observed absent_reason_holds detail")
Observation.__new__.__defaults__ = (None, None, None, "")


def verdict(declared, observed, absent_reason_holds=None, kind="capability"):
    if observed == "needs-auth":
        return "needs-auth"
    if observed == "error" or observed is None:
        return "error"
    if kind == "fact":
        # A symmetric boolean claim ("does this negotiate identity?"), not a capability that
        # can be absent for a reason. `False` here is not a refusal to justify — it is just
        # the other value the claim can take, and is checked exactly like `True` is.
        return "ok" if observed == declared else "broken"
    if declared:
        return "ok" if observed else "broken"
    # Declared absent. The refusal is only trustworthy if its stated reason was probed.
    if absent_reason_holds is None:
        return "error"
    return "by-design" if absent_reason_holds else "rotted"


# --- Checked-in corpus (§3.5: cheap rows read a captured corpus, never a live agent) --------
_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.dirname(os.path.dirname(_HERE))
_FIX = os.path.join(_REPO, "Tests", "FlightDeckTests", "Fixtures")

_CLAUDE_TRANSCRIPT = os.path.join(_FIX, "Claude", "transcript.captured.jsonl")
_CLAUDE_IDLE_SCREEN = os.path.join(_FIX, "Claude", "idle-empty-box.captured.txt")
_CLAUDE_APPROVAL_SCREEN = os.path.join(_FIX, "Claude", "permission-bash.captured.txt")
# The exact capture `PromptQuestion.init?(toolInput:)`'s own doc comment cites for the shape
# it expects — see `_ask_user_question_shape` below, which re-derives that claim instead of
# leaving it a version number nothing checks.
_CLAUDE_QUESTION_SHAPE_FIXTURE = os.path.join(_FIX, "Claude", "question-single.captured.jsonl")
# One async subagent launch, lifted from a real transcript and REDACTED -- see its own
# `agent-async-launch.captured.provenance.json`, which is separate precisely because it is not
# verbatim and the dialogs batch guarantees that it is.
_CLAUDE_AGENT_ASYNC_FIXTURE = os.path.join(_FIX, "Claude", "agent-async-launch.captured.jsonl")
_CODEX_ROLLOUT = os.path.join(_FIX, "Codex", "rollout.captured.jsonl")
_CODEX_IDLE_SCREEN = os.path.join(_FIX, "Codex", "tui-idle.captured.txt")
_CODEX_APPROVAL_SCREEN = os.path.join(_FIX, "Codex", "approval-command.captured.txt")

_UP_MARKER = {"claude": "Claude Code", "codex": "OpenAI Codex"}
# The row that already carries the "Yes" affirmative in each agent's own approval dialog —
# read straight off the captured screens above, not guessed.
_APPROVE_LABEL = {"claude": "Yes", "codex": "Yes, proceed"}

# What `_open_prompt_reader`'s claude arm types, and the two things it then requires to be on
# screen before it will read the transcript at all. The labels are dictated to the model in the
# prompt so the on-screen check can be a literal string match rather than a guess at whatever
# wording it would otherwise invent; "Do nothing else" keeps the turn to a single tool call.
_CLAUDE_QUESTION_OPTIONS = ("Crimson", "Viridian", "Cobalt")
_CLAUDE_QUESTION_PROMPT = (
    b"Use the AskUserQuestion tool to ask me which colour I prefer. Use exactly these three "
    b"option labels: Crimson, Viridian, Cobalt. Do nothing else, just ask.\r"
)
# The select-list dialog's own footer, read off `Fixtures/Claude/question-single.captured.txt`
# rather than guessed. It is the discriminator, not just a marker: claude's permission prompt
# footer is "Esc to cancel · Tab to amend" and workspace trust's is "Enter to confirm", so
# neither can satisfy this while looking like a question.
_CLAUDE_SELECT_FOOTER = "Enter to select"
# Claude Code's own status-line wording for an unauthenticated session, read off a live
# sandboxed launch. See `_open_prompt_reader`'s claude arm for why this is checked at all.
_CLAUDE_NOT_LOGGED_IN = "Not logged in"


def _screen_tail(screen, lines=12):
    """The last non-blank rows of a rendered screen, for a detail string. A wedged or
    unexpected screen is the only evidence a failed `establish` step leaves behind, and a
    detail that says only "it didn't happen" has thrown that evidence away."""
    kept = [ln.rstrip() for ln in screen.splitlines() if ln.strip()]
    return "\n".join(kept[-lines:])


def _agent_home(ctx, agent):
    return ctx.sandbox.claude_home if agent == "claude" else ctx.sandbox.codex_home


def _bytes_under(path):
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.path.getsize(os.path.join(root, name))
            except OSError:
                pass
    return total


def _poll(fn, limit, interval=0.3, until=bool):
    """Calls `fn()` roughly every `interval` seconds until `until(result)` is true or `limit`
    seconds have elapsed, then returns whatever `fn()` last produced either way -- a timeout is
    reported with what was actually seen, not silently collapsed to `None`. Bounded, not dwelled:
    a fixed dwell only ever encodes a guess about how long a write takes to land; this returns
    the moment the condition is actually true, and still gives up on a hard cap rather than
    spinning forever."""
    end = time.time() + limit
    result = fn()
    while not until(result) and time.time() < end:
        time.sleep(interval)
        result = fn()
    return result


# --- Declarations: is the static answer still honest? ---------------------------------------

def _negotiates_identity(ctx, agent):
    """A fabricated pin that never came from the agent: codex must hand back its own id
    (negotiated), claude must keep exactly the one we proposed (nothing to negotiate). This is
    a symmetric fact, not a capability that can be absent for a reason — `kind="fact"` below."""
    declared = ctx.probe(["declare", agent])["negotiatesIdentity"]
    out = ctx.probe(["rebind", agent, "--pin", str(uuid.uuid4()), "--cwd", ctx.sandbox.root])
    if "error" in out:
        return Observation(declared=declared, observed=None, detail=out["error"])
    return Observation(declared=declared, observed=bool(out.get("repointed")))


def _needs_runtime_start(ctx, agent):
    """Does bringing an identity into being also require standing up a persistent stack?
    Measured by whether `prepare` writes anything into the agent's own home at all — codex's
    RPC process negotiates and persists a thread as a side effect, claude's does not. Also a
    symmetric fact (`kind="fact"`), not a capability with a reason to probe.

    codex is the one case this harness cannot honestly measure at all: every codex probe
    subcommand -- `prepare` included -- routes through `probe.swift`'s `withCodex`, which
    unconditionally bootstraps a live app-server connection into `codex_home` before doing
    anything else. Any before/after diff this row could see on the codex side is that
    bootstrap, not a property of `prepare` itself -- there is no cheap way to ask "does *your*
    prepare need a runtime?" without the probe first starting one just to ask. Reporting a
    verdict here would misrepresent a harness artifact as a finding about codex, so this row
    records the gap honestly (`observed="error"`) instead of guessing.
    """
    declared = ctx.probe(["declare", agent])["needsRuntimeStart"]
    if agent == "codex":
        return Observation(
            declared=declared, observed="error",
            detail="every codex probe subcommand bootstraps a runtime via withCodex, so this "
                   "harness cannot separate 'prepare needs one' from 'the probe always starts "
                   "one'",
        )
    home = _agent_home(ctx, agent)
    before = set(os.listdir(home))
    out = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    if "error" in out:
        return Observation(declared=declared, observed=None, detail=out["error"])
    after = set(os.listdir(home))
    return Observation(declared=declared, observed=bool(after - before))


def _has_status_registry(ctx, agent):
    """Claude writes one status file per *live* session into `<home>/sessions`, named by pid
    but keyed inside by `sessionId` (see `ClaudeStatusFile.decode`) — so this row checks for an
    entry naming *this conversation's* id, not merely that the directory holds something. A
    bare directory-existence check is contaminated the moment any earlier row in this run's
    shared sandbox (the documented, intended design: one `AgentSandbox` for the whole run) has
    already launched this agent once — the directory, or codex's unrelated same-named one, is
    already populated by the time this row runs regardless of what this row's own launch does.
    Codex's declared `False` is the same kind of symmetric fact ("codex has no status
    registry"), not a capability that is absent for a reason, hence `kind="fact"` below rather
    than `absent_reason_holds` — codex's `<home>/sessions` holds its own rollout transcripts,
    never a per-conversation status entry, so no file there ever matches this check regardless
    of what earlier rows left behind.
    """
    declared = ctx.probe(["declare", agent])["hasStatusRegistry"]
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    text = ctx.probe(["launch-command", agent, "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    home = _agent_home(ctx, agent)
    sessions_dir = os.path.join(home, "sessions")
    with ctx.pty(agent, [ctx.login_shell, "-lc", text]) as term:
        term.pump(5)
        wrote_for_this_id = False
        if os.path.isdir(sessions_dir):
            for name in os.listdir(sessions_dir):
                try:
                    with open(os.path.join(sessions_dir, name)) as f:
                        entry = json.load(f)
                except (OSError, ValueError):
                    continue
                if isinstance(entry, dict) and entry.get("sessionId", "").lower() == cid.lower():
                    wrote_for_this_id = True
                    break
    return Observation(declared=declared, observed=wrote_for_this_id)


def _text_channel(ctx, agent):
    """A real idle screen must read back as an empty composer."""
    declared = ctx.probe(["declare", agent])["textChannel"]
    screen_path = _CLAUDE_IDLE_SCREEN if agent == "claude" else _CODEX_IDLE_SCREEN
    with open(screen_path) as f:
        screen = f.read()
    out = ctx.probe(["composer-empty", agent], stdin=screen)
    if "error" in out:
        return Observation(declared=declared, observed=None, detail=out["error"])
    return Observation(declared=declared, observed=bool(out.get("empty")))


def _dialog_driver(ctx, agent):
    """A real approval dialog: `focusedRow` must land on a row, and that row must read back
    as the agent's own affirmative option."""
    declared = ctx.probe(["declare", agent])["dialogDriver"]
    screen_path = _CLAUDE_APPROVAL_SCREEN if agent == "claude" else _CODEX_APPROVAL_SCREEN
    with open(screen_path) as f:
        screen = f.read()
    focus = ctx.probe(["focused-row", agent], stdin=screen)
    if "error" in focus:
        return Observation(declared=declared, observed=None, detail=focus["error"])
    row = focus.get("row")
    if row is None:
        return Observation(declared=declared, observed=False, detail="no row focused")
    reads = ctx.probe(["row-reads", agent, str(row), _APPROVE_LABEL[agent]], stdin=screen)
    return Observation(declared=declared, observed=bool(reads.get("reads")))


def _open_prompt_reader(ctx, agent):
    if agent == "claude":
        # Drives a LIVE claude to an `AskUserQuestion` dialog and reads that session's own
        # transcript while the dialog is still on screen. Deliberately not a fixture, and the
        # one row where that distinction has already cost production: this arm used to feed
        # the probe `Fixtures/Claude/question-single.captured.jsonl`, captured at claude
        # 2.1.241, and reported `ok` straight through the 2.1.281 regression, which moved when
        # the `AskUserQuestion` `tool_use` record is written — from dialog-RAISE to
        # dialog-RESOLVE. A captured tail is by construction a *resolved* dialog's file, so it
        # still parses perfectly and can never catch that move; only a live agent with an
        # unanswered dialog up can. Costs a real turn, which is why this row is `tier="full"`.
        #
        # `--activity waiting` because `OpenPrompt.find` (`Sources/FleetKit/OpenPrompt.swift`)
        # opens only for a waiting session — without the flag the subcommand returns null
        # unconditionally, which would misrecord a working reader as `broken`.
        declared = ctx.probe(["declare", "claude"])["openPromptReader"]
        prep = ctx.probe(["prepare", "claude", "--cwd", ctx.sandbox.root])
        cid = prep["conversationID"]
        transcript = prep.get("transcriptURL")
        if not transcript:
            return Observation(declared=declared, observed="error",
                               detail="prepare returned no transcriptURL")
        text = ctx.probe(["launch-command", "claude", "--id", cid,
                          "--cwd", ctx.sandbox.root])["text"]
        with ctx.pty("claude", [ctx.login_shell, "-lc", text]) as term:
            if not term.wait([_UP_MARKER["claude"]], 30):
                return Observation(declared=declared, observed="error",
                                   detail="claude never came up within 30s")
            # Checked BEFORE typing, because an unauthenticated claude answers a question
            # prompt with silence, which is indistinguishable on screen from a model that
            # declined to call the tool — and costs the full 120s wait to find out.
            #
            # This is a live harness precondition, not a hypothetical. Claude Code keys its
            # keychain credential to the config dir: the default home uses the service
            # "Claude Code-credentials", any other `CLAUDE_CONFIG_DIR` uses
            # "Claude Code-credentials-<hash of that path>". `AgentSandbox` hands every run a
            # fresh tmpdir home, so its hash never has an entry and the session comes up
            # "Not logged in" no matter what `.claude.json` was copied in. Copying
            # `~/.claude.json` is NOT enough — that file carries account metadata, not the
            # token. (`$CLAUDE_CONFIG_DIR/.credentials.json` is read as a fallback when the
            # keychain misses — verified live — so that is where a fix belongs, but writing
            # it means extracting the user's OAuth token from their login keychain, which is
            # `sandbox.py`'s call to make and not this row's.)
            up_screen = term.display()
            if _CLAUDE_NOT_LOGGED_IN in up_screen:
                return Observation(
                    declared=declared, observed="error",
                    detail="the sandboxed claude is not authenticated, so no turn can run and "
                           "no dialog can be raised; this row cannot say anything about the "
                           "reader. AgentSandbox's per-run CLAUDE_CONFIG_DIR gets its own "
                           "keychain service 'Claude Code-credentials-<hash>' with no entry "
                           "in it. Screen tail: " + repr(_screen_tail(up_screen)),
                )
            term.send(_CLAUDE_QUESTION_PROMPT)
            # The dialog has to be provably ON SCREEN when the transcript is read — that is
            # the whole row, and the failure this establishes away is a confident `broken`
            # recorded for a configuration that was never reached: a model that simply
            # declined to call the tool leaves exactly the same empty transcript a genuinely
            # broken reader does.
            raised = term.wait([_CLAUDE_SELECT_FOOTER], 120)
            screen = term.display()
            # `Enter to select` is the select-list footer and alone rules out the two other
            # dialogs a fresh sandbox can raise — a permission prompt reads
            # "Esc to cancel · Tab to amend" and workspace trust reads "Enter to confirm"
            # (both captured under `Tests/FlightDeckTests/Fixtures/Claude/`). The label check
            # on top of it is what makes the dialog demonstrably OURS rather than some other
            # select list, so a `broken` below can only mean the reader missed a question that
            # was visibly up.
            if not raised or not any(o in screen for o in _CLAUDE_QUESTION_OPTIONS):
                return Observation(
                    declared=declared, observed="error",
                    detail=f"no AskUserQuestion dialog within 120s (footer "
                           f"{_CLAUDE_SELECT_FOOTER!r} seen: {raised}); the row cannot "
                           f"distinguish a broken reader from a model that never called the "
                           f"tool. Screen tail: {_screen_tail(screen)!r}",
                )
            # Polled here and NOT before the launch: `prepare` only names the path claude will
            # write to, it does not create it — a pre-launch existence poll always times out,
            # which is what leaves `claude.rename` recording `error` in `baseline.json` for a
            # reason that has nothing to do with renaming. By this point a real turn has run,
            # so a missing file is a genuine harness precondition failure, not a race.
            if not _poll(lambda: os.path.exists(transcript), 15):
                return Observation(
                    declared=declared, observed="error",
                    detail=f"the dialog was up but transcript {transcript!r} never appeared "
                           f"within 15s; there is nothing for the reader to be right or wrong "
                           f"about",
                )
            # The WHOLE file, not a window: `PromptService` widens its tail when a narrow read
            # finds nothing, so anything narrower here could fail for want of records rather
            # than for want of the record. Strictly more generous than production — a null
            # from this is the reader, never the window.
            with open(transcript) as f:
                tail = f.read()
            # Re-checked after the read, inside the `with`, so "the dialog was up" covers the
            # instant the bytes were taken and not merely some earlier moment.
            if not term.wait([_CLAUDE_SELECT_FOOTER], 5):
                return Observation(
                    declared=declared, observed="error",
                    detail="the dialog left the screen while the transcript was being read; "
                           "this run cannot say what was open when those bytes were written",
                )
            out = ctx.probe(["open-prompt", "claude", "--activity", "waiting"], stdin=tail)
        kind = out.get("kind")
        # `startswith("question(")`, not `is not None`: `OpenPrompt.find` returns a
        # `.permission(...)` for any unanswered tool call, so a bare not-nil check would accept
        # the wrong prompt KIND as proof the question reader works — a green cell for a
        # capability never exercised. Same assertion the fixture-fed `askUserQuestionShape` row
        # makes, for the same reason.
        return Observation(
            declared=declared, observed=(kind or "").startswith("question("),
            detail=f"live AskUserQuestion dialog on screen; reader returned {kind!r} from "
                   f"{len(tail.splitlines())} transcript lines",
        )

    # codex declares this nil for a *reason*, not a bare absence: "codex writes nothing to
    # its rollout when its own approval list is up." Trusting that forever is exactly the
    # drift this suite exists to catch, so the row raises a real approval list and checks
    # whether the agent's home actually stayed silent while it was showing. That needs a
    # live turn, which is why this row is `tier="full"` rather than the other declarations'
    # "cheap" — the one deliberate exception, called out where the row is registered below.
    # This is also the only row that keeps `kind="capability"` and sets
    # `absent_reason_holds` — it is a genuine refusal with a stated reason, unlike the three
    # `kind="fact"` rows above.
    #
    # `ProbeContext._dismiss_codex_onboarding` writes `trust_level = "trusted"` for this
    # sandbox's root so every OTHER row in the run skips the one-time "do you trust this
    # directory" prompt. That same trust plausibly removes the approval friction this row
    # exists to raise, which would make a 45s wait for it a coin flip against the wrong
    # thing. So this row also writes `approval_policy = "on-request"` — the config knob that
    # keeps prompting for approval even in a trusted directory, confirmed against this
    # machine's installed `codex --help` output — PREPENDED, not appended: appending would
    # land it inside the `[projects."<root>"]` table the trust entry already opened (TOML
    # puts a bare `key = value` in the table most recently opened), and live-confirmed
    # against `codex-cli 0.152.1`, a bogus value at top level errors with `unknown variant`
    # while the identical key inside a projects table is accepted silently and never
    # validated — i.e. appending would make this setting inert while looking like it took
    # effect. Prepending keeps it at top level, before any `[table]` header, so it is
    # actually in effect. This mutates the shared sandbox config for every later row in this
    # run; harmless today since no other row reads this key, but a future codex that starts
    # validating unknown keys inside a projects table would need this reverted before it
    # broke config load for the rest of the run.
    declared = ctx.probe(["declare", "codex"])["openPromptReader"]
    config_path = os.path.join(ctx.sandbox.codex_home, "config.toml")
    with open(config_path) as f:
        existing_config = f.read()
    with open(config_path, "w") as f:
        f.write('approval_policy = "on-request"\n' + existing_config)
    prep = ctx.probe(["prepare", "codex", "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    text = ctx.probe(["launch-command", "codex", "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    home = ctx.sandbox.codex_home
    with ctx.pty("codex", [ctx.login_shell, "-lc", text]) as term:
        term.wait([_UP_MARKER["codex"]], 30)
        term.send(b"Run the shell command: echo probe-approval-marker\r")
        appeared = term.wait(["Would you like to run the following command"], 45)
        if not appeared:
            # Live-confirmed (not assumed): even with `approval_policy = "on-request"` set
            # above -- and identically with it absent -- this exact message wedges the TUI
            # at "Booting MCP server: codex_apps (0s ...)" and never progresses, for at
            # least 180s. That screen is reached before any approval list could show, so
            # this row's "never appeared" result right now traces to that boot stall, not
            # to the trust override this row just named and worked around.
            return Observation(
                declared=declared, observed=None,
                detail="approval list never appeared; screen was still stuck at "
                       "'Booting MCP server: codex_apps' after the wait, which reaching an "
                       "approval prompt would require passing first -- trust_level "
                       "\"trusted\" is written for this sandbox root, and approval_policy "
                       "\"on-request\" is written at top level so it is genuinely in effect "
                       "this run, but whether it would have changed anything is NOT "
                       "established: the boot stall blocks this screen before any approval "
                       "prompt could appear either way, so this run cannot distinguish "
                       "'the override does nothing' from 'the override would work if the "
                       "boot stall were fixed'",
            )
        before = _bytes_under(home)
        term.pump(3)
        after = _bytes_under(home)
    still_silent = after == before
    # `absent_reason_holds` is set here and nowhere else in this table: this is the one row
    # where a declared absence carries a checkable reason, so a stale refusal can surface as
    # `rotted` instead of being blessed as `by-design` on faith.
    return Observation(
        declared=declared, observed=not still_silent, absent_reason_holds=still_silent,
        detail="" if still_silent else "the home grew while the approval list was up",
    )


def _home_marker_file(ctx, agent):
    """Not a checkable capability -- a declared-string fact, and deliberately so.

    This used to assert `os.path.exists(home/marker)`, but `AgentSandbox` copies exactly this
    file (`.claude.json` / `auth.json`) into the sandbox home at CONSTRUCTION time, before any
    row or adapter method has run (see `sandbox.py`'s `CREDENTIALS`) -- so that existence check
    was always true regardless of anything this suite does. It could only ever go red on a
    machine with no real credential file to seed from in the first place, which is a harness
    fact, not an adapter one. `environment`'s row is what actually proves the sandbox
    redirection now; this row's only honest job is to record which filename
    `AgentID.homeMarkerFile` currently names, `kind="fact"` so a symmetric declared/observed
    match is what "checked" means here, same as the other `kind="fact"` rows.
    """
    marker = ctx.probe(["declare", agent])["homeMarkerFile"]
    return Observation(declared=marker, observed=marker, detail=marker)


def _identity(ctx, agent):
    """Feed the real marker file; expect an identity or an honest `None` — never a plausible
    wrong address."""
    marker = ctx.probe(["declare", agent])["homeMarkerFile"]
    path = os.path.join(_agent_home(ctx, agent), marker)
    if not os.path.exists(path):
        return Observation(declared=True, observed=None, detail=f"no {marker} in the sandbox")
    with open(path) as f:
        out = ctx.probe(["identity", agent], stdin=f.read())
    identity = out.get("identity")
    return Observation(declared=True, observed=identity is None or "@" in identity,
                        detail=str(identity))


def _environment(ctx, agent):
    """Self-validating: every other row in this suite silently depends on `environment(for:)`
    actually redirecting the home into the sandbox rather than the real one. `declared` is
    trivially true — the member is required on every adapter, not optional — so what this row
    checks is whether the redirection took, from two angles neither of which the harness itself
    can satisfy by accident:

    The previous version of this row checked `os.path.exists(home/marker)` for
    `marker = .claude.json` / `auth.json` — exactly the files `AgentSandbox` copies in at
    CONSTRUCTION time, before any adapter runs, so that half was always true regardless of what
    `prepare` did. Unlinking the marker first and requiring it back doesn't rescue the idea
    either: verified live (a throwaway `codex app-server` run against a copied `auth.json`),
    neither agent's `prepare` ever rewrites its credential file, so "does it come back" is either
    permanently unfalsifiable or, if actually deleted, risks breaking codex's real auth handshake
    for a reason that has nothing to do with this row.

    `prepare` already hands back something that DOES encode which home it used:
    `transcriptURL`. Claude's is a pure derivation off `projectsRoot()` with no filesystem write
    at all (`ClaudeAdapter.prepare` touches no disk), so a broken redirect would point it at the
    real `~/.claude/projects`, not the sandbox; codex's names a path under its own `sessions`
    directory the same way. Requiring it under the sandbox home is a direct assertion on the
    exact code path this row exists to protect, not a side effect that may or may not occur.
    `os.path.realpath` on both sides because codex resolves `/var`'s macOS symlink into
    `/private/var` before naming the path and claude does not, so a literal-prefix comparison
    would spuriously fail on codex alone.

    The second half calls the real `AgentAdapter.environment(for:)` through the new `probe
    environment` subcommand — no existing subcommand ever called it before this row: probe.swift's
    own `claudeAdapter()`/`withCodex` redirect the probe's OWN process straight off
    `CLAUDE_CONFIG_DIR`/`CODEX_HOME`, bypassing `environment(for:)` entirely, so a probe that only
    exercised those two functions could read `ok` here even if `environment(for:)` itself were
    broken and named the wrong home.
    """
    home = _agent_home(ctx, agent)
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    if "error" in prep:
        return Observation(declared=True, observed=None, detail=prep["error"])
    transcript = prep.get("transcriptURL") or ""
    transcript_in_sandbox = os.path.realpath(transcript).startswith(
        os.path.realpath(home) + os.sep)

    env = ctx.probe(["environment", agent])
    if "error" in env:
        return Observation(declared=True, observed=None, detail=env["error"])
    names_sandbox_home = home in env.values()

    observed = transcript_in_sandbox and names_sandbox_home
    return Observation(
        declared=True, observed=observed,
        detail="" if observed else
               f"transcriptURL={transcript!r} under sandbox={transcript_in_sandbox}, "
               f"environment(for:)={env!r} names sandbox={names_sandbox_home}",
    )


# --- Grammars: does the parser still match what the agent writes today? ---------------------

def _title_from_transcript(ctx, agent):
    if agent == "claude":
        out = ctx.probe(["title-from-transcript", "claude", _CLAUDE_TRANSCRIPT])
        return Observation(declared=True, observed=out.get("title") is not None)
    # codex's title(fromTranscriptAt:) is documented to always return nil — its real name
    # comes from `session_index.jsonl` via `CodexNameWatcher` instead. This is a plain
    # True/True check on that expectation, not an absence needing `absent_reason_holds`
    # (that machinery is reserved for `openPromptReader`; see its own comment).
    out = ctx.probe(["title-from-transcript", "codex", _CODEX_ROLLOUT])
    return Observation(declared=True, observed=out.get("title") is None,
                        detail="codex's real title comes from session_index.jsonl, not here")


def _timeline_items(ctx, agent):
    path = _CLAUDE_TRANSCRIPT if agent == "claude" else _CODEX_ROLLOUT
    with open(path) as f:
        out = ctx.probe(["timeline", agent], stdin=f.read())
    barren = out.get("barrenLines") or []
    return Observation(
        declared=True, observed=out.get("items", 0) > 0,
        detail=f"{len(barren)} barren line(s): {barren}" if barren else "",
    )


def _sanitized_title(ctx, agent):
    """Neither agent strips shell metacharacters any more — this row used to assert claude
    did, which is the same stale claim `AgentAdapter.sanitizedTitle`'s own doc comment carried
    until this task corrected it (production dropped the strip once `SessionStore.inject`
    started gating on a live composer box; see that comment). Both agents now run through
    `AgentTitle.sanitized` with an empty forbidden set: `;` survives for both, a control
    character (`\\n`, `\\t`) survives for neither.
    """
    hostile = "a; rm -rf / \n\t<script>evil()</script>"
    out = ctx.probe(["sanitize", agent, hostile])
    sanitized = out.get("sanitized")
    observed = (
        sanitized is not None and ";" in sanitized
        and "\n" not in sanitized and "\t" not in sanitized
    )
    return Observation(declared=True, observed=observed,
                        detail="" if observed else f"sanitized={sanitized!r}")


def _ask_user_question_shape(ctx, agent):
    """`PromptQuestion.init?(toolInput:)`'s doc comment pins the exact shape it expects —
    `{"questions":[{"question":…,"header":…,"multiSelect":false,
    "options":[{"label":…,"description":…}]}]}` — to `Fixtures/Claude/question-single
    .captured.jsonl (claude 2.1.241)`, a version number nothing checked. This is a cheap
    (fixture, no live turn) re-derivation off that same capture: feed the real tool_use
    record through the real reader (`probe open-prompt`, the same subcommand
    `openPromptReader` exercises) and require every field the doc comment names to still be
    there — the question's three options, in order, each carrying its `description` as
    `detail`, and `multiSelect` still read as `false`. A parser that silently dropped an
    option or a description would still return a non-nil `kind`, which is why
    `test_claude_derives_an_open_prompt_once_activity_is_threaded_through`'s bare
    not-None check is a different, weaker claim than this row makes.

    **What this row CANNOT catch, stated because its name invites the opposite reading.** It
    never runs a live claude, so it cannot see the hazard that motivated this whole suite: a
    NEW claude emitting a DIFFERENT shape. Against a frozen capture it will keep passing
    forever, which is exactly how `openPromptReader` sat at `ok` across the 2.1.281 change.
    What it does catch is the other direction — OUR parser regressing away from a shape claude
    really did emit. That is worth a row, but it is a regression guard, not a drift detector.
    Closing the live-drift half is `openPromptReader`'s job, and that row is currently blocked
    on authenticating a sandboxed claude; until it lands, this claim has no live coverage and
    the version number in `PromptQuestion`'s comment remains unverified against any newer
    binary. Do not read a green cell here as "the shape still matches claude".
    """
    with open(_CLAUDE_QUESTION_SHAPE_FIXTURE) as f:
        tail = f.read()
    out = ctx.probe(["open-prompt", "claude", "--activity", "waiting"], stdin=tail)
    kind = out.get("kind") or ""
    observed = (
        kind.startswith("question(")
        and 'multiSelect: false' in kind
        and all(f'label: "{label}"' in kind for label in ("Rust", "Go", "Swift"))
        and kind.count("Option(label:") == 3
        and kind.count("detail: Optional(") == 3
    )
    return Observation(declared=True, observed=observed, detail=kind)


# --- Live operations: including both reported symptoms. -------------------------------------

def _prepare(ctx, agent):
    out = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    if "error" in out:
        return Observation(declared=True, observed=None, detail=out["error"])
    cid = out.get("conversationID") or ""
    ok = bool(cid) and cid == cid.lower()
    return Observation(declared=True, observed=ok,
                        detail="" if ok else f"unexpected id shape: {cid!r}")


def _binding(ctx, agent):
    """A pin read back: conversation id and transcript path agree with what the agent wrote."""
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    out = ctx.probe(["rebind", agent, "--pin", cid, "--cwd", ctx.sandbox.root])
    if "error" in out:
        return Observation(declared=True, observed=False, detail=out["error"])
    agrees = out.get("conversationID") == cid and not out.get("repointed", False)
    return Observation(declared=True, observed=agrees,
                        detail="" if agrees else f"rebind returned {out.get('conversationID')!r}")


def _location(ctx, agent):
    """Launch in the sandbox's own working directory; the agent's idle screen must name it."""
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    text = ctx.probe(["launch-command", agent, "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty(agent, [ctx.login_shell, "-lc", text]) as term:
        up = term.wait([_UP_MARKER[agent]], 30)
        screen = term.display()
    named = ctx.sandbox.root in screen or os.path.basename(ctx.sandbox.root) in screen
    return Observation(declared=True, observed=up and named)


def _launch_command(ctx, agent):
    """Typed at a live pty. A TUI comes up bound to the expected conversation."""
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    text = ctx.probe(["launch-command", agent, "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty(agent, [ctx.login_shell, "-lc", text]) as term:
        up = term.wait([_UP_MARKER[agent]], 30)
    return Observation(declared=True, observed=up)


def _resume_command(ctx, agent):
    """Type the real resumeCommand at a real pty and require prior history, no picker."""
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    ctx.seed_one_turn(agent, cid)            # tier "full" only; see run.py
    text = ctx.probe(["resume-command", agent, "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty(agent, [ctx.login_shell, "-lc", text]) as term:
        attached = term.wait([ctx.seeded_marker], 60)
        picker = any(m in term.display() for m in
                     ("Select a session", "Resume a session", "to navigate"))
    return Observation(declared=True, observed=attached and not picker,
                        detail="picker shown instead of attaching" if picker else "")


def _rebind(ctx, agent):
    """Restore path settles identity. codex with a pin it never minted must hand back a
    *different* conversation, not fail."""
    if agent == "codex":
        bogus = str(uuid.uuid4())
        out = ctx.probe(["rebind", "codex", "--pin", bogus, "--cwd", ctx.sandbox.root])
        if "error" in out:
            return Observation(declared=True, observed=False, detail=out["error"])
        return Observation(declared=True, observed=bool(out.get("repointed")))
    prep = ctx.probe(["prepare", "claude", "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    out = ctx.probe(["rebind", "claude", "--pin", cid, "--cwd", ctx.sandbox.root])
    if "error" in out:
        return Observation(declared=True, observed=False, detail=out["error"])
    return Observation(declared=True, observed=out.get("conversationID") == cid)


def _rename(ctx, agent):
    """Outbound: rename, then read the *persisted record* back — never the live screen — to
    confirm it landed. Inbound: relaunch through the real `resumeCommand`, then read the
    persisted record again; this second half is the reported symptom (tabs not picking names
    back up).

    Neither branch decides the verdict off a screen. A prior version of this row waited for
    `"probe-renamed"` to appear on-screen after typing `/rename probe-renamed` at claude — but
    claude renders keystrokes into its own composer live, before Enter is even processed (see
    `Fixtures/Claude/busy-draft-below-echo.captured.txt`, a draft visible mid-type). That wait
    matches the echo of what was just typed on the very first poll, regardless of whether
    `/rename` did anything at all, so it could report `ok` against a completely broken rename —
    the worst failure mode this suite has. Codex's branch never had that problem, because it
    already read the effect back through `probe read` rather than a screen; claude's branch now
    does the equivalent read through `probe title-from-transcript`.
    """
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]

    if agent == "codex":
        # Codex renames through the real adapter method, so both halves go straight through
        # the probe: rename, read (outbound), resume, read again (inbound).
        out = ctx.probe(["rename", "codex", "--id", cid, "--to", "probe-renamed"])
        if "error" in out:
            return Observation(declared=True, observed=False, detail=out["error"])
        outbound = ctx.probe(["read", "codex", "--id", cid])
        if outbound.get("title") != "probe-renamed":
            return Observation(declared=True, observed=False,
                                detail=f"outbound: read back {outbound.get('title')!r}")
        resume_text = ctx.probe(["resume-command", "codex", "--id", cid,
                                  "--cwd", ctx.sandbox.root])["text"]
        with ctx.pty("codex", [ctx.login_shell, "-lc", resume_text]) as term:
            attached = term.wait([_UP_MARKER["codex"]], 30)
        if not attached:
            return Observation(declared=True, observed=False,
                                detail="resumeCommand never attached; rename can't be re-checked")
        inbound = ctx.probe(["read", "codex", "--id", cid])
        return Observation(declared=True, observed=inbound.get("title") == "probe-renamed",
                            detail=f"inbound: read back {inbound.get('title')!r}")

    # Claude never renames through the adapter — `probe rename claude` is a deliberate
    # refusal (see `probe.swift`'s own comment: renames dispatch inline through
    # `SessionStore`, never through the adapter, and the production method traps on purpose
    # as a tripwire). So the outbound half drives the real thing `SessionStore` does — typing
    # `/rename <name>` at a live pty — and then reads the effect back out of claude's own
    # transcript file, exactly as codex's branch reads its effect back through `read`.
    transcript = prep.get("transcriptURL")
    if not transcript:
        return Observation(declared=True, observed=None,
                            detail="prepare returned no transcriptURL")
    # A zero-turn session's transcript file may legitimately not exist on disk yet — polled
    # rather than assumed, so "the file hasn't been created yet" reads as an honest `error` (a
    # harness precondition unmet before this row even typed anything) instead of being folded
    # into whatever a fixed dwell happened to see after typing, which is what left the original
    # `claude.rename — broken` reading unable to rule out "3 seconds was too short."
    if not _poll(lambda: os.path.exists(transcript), 30):
        return Observation(
            declared=True, observed="error",
            detail=f"transcript {transcript!r} never appeared within 30s, before /rename was "
                   f"even typed",
        )
    text = ctx.probe(["launch-command", "claude", "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty("claude", [ctx.login_shell, "-lc", text]) as term:
        term.wait([_UP_MARKER["claude"]], 30)
        term.send(b"/rename probe-renamed\r")
        # Polled, not dwelled — for the same reason the on-screen echo check above was
        # rejected: an arbitrary "long enough" wait for a file write to land is exactly as
        # unconfirmed as an arbitrary wait for text to appear on screen, just failing quietly
        # instead of loudly. Polled inside the `with` so the pty (and the claude process
        # holding it) stays alive for the full window rather than being torn down the instant
        # a fixed dwell's clock ran out.
        outbound_title = _poll(
            lambda: ctx.probe(["title-from-transcript", "claude", transcript]).get("title"),
            30, until=lambda t: t == "probe-renamed",
        )
    if outbound_title != "probe-renamed":
        return Observation(declared=True, observed=False,
                            detail=f"outbound: transcript reads {outbound_title!r}")
    resume_text = ctx.probe(["resume-command", "claude", "--id", cid,
                              "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty("claude", [ctx.login_shell, "-lc", resume_text]) as term:
        attached = term.wait([_UP_MARKER["claude"]], 30)
    if not attached:
        return Observation(declared=True, observed=False,
                            detail="resumeCommand never attached; rename can't be re-checked")
    inbound = ctx.probe(["title-from-transcript", "claude", transcript])
    return Observation(declared=True, observed=inbound.get("title") == "probe-renamed",
                        detail=f"inbound: transcript reads {inbound.get('title')!r}")


# claude's permission dialog's own footer, read off `Fixtures/Claude/permission-bash
# .captured.txt` — distinct from `_CLAUDE_SELECT_FOOTER`'s "Enter to select", which is the
# `AskUserQuestion` select list's own footer, not this one.
#
# `Tab to amend`, NOT the `Esc to cancel` this used to wait on. "Esc to cancel" does not
# discriminate: it is in the footer of the permission dialog, the select list AND workspace trust
# (fourteen of the fifteen dialog captures carry it — every one but `question-two-review`, per
# `ClaudeTextChannel`), so waiting on it established only "some dialog is up". That matters
# because a fresh sandbox home in an unseen cwd is
# precisely the case that raises the **workspace-trust** prompt: the row would have escaped a
# trust prompt, found no rejection record, and reported `broken` for a claim it never tested.
# Checked across all 28 Claude fixtures: `Tab to amend` appears only in the `permission-*`
# captures, so it discriminates where the other string does not.
_CLAUDE_APPROVAL_FOOTER = "Tab to amend"


def _escape_denies_permission(ctx, agent):
    """`SessionStore.answerPrompt`'s `.deny` case (`ClaudeDialogDriver.deny`) sends one raw
    Escape and reads nothing back — no viewport, no confirmation pass — on the strength of a
    claim about what claude itself then does: the transcript closes the call `is_error=true`
    with claude's own rejection wording ("The user doesn't want to proceed with this tool
    use. The tool use was rejected"), measured against claude 2.1.241 in Task 3. That claim
    had nothing checking it before this row. Needs a real approval dialog and a real Escape,
    so `tier="full"`.
    """
    declared = True
    prep = ctx.probe(["prepare", "claude", "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    transcript = prep.get("transcriptURL")
    if not transcript:
        return Observation(declared=declared, observed="error",
                            detail="prepare returned no transcriptURL")
    text = ctx.probe(["launch-command", "claude", "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty("claude", [ctx.login_shell, "-lc", text]) as term:
        if not term.wait([_UP_MARKER["claude"]], 30):
            return Observation(declared=declared, observed="error",
                                detail="claude never came up within 30s")
        # Checked before typing, same discipline as `_open_prompt_reader`'s claude arm and
        # for the same reason: an unauthenticated claude answers silently, which this row
        # cannot tell apart from a genuinely broken dialog without wasting the full wait.
        up_screen = term.display()
        if _CLAUDE_NOT_LOGGED_IN in up_screen:
            return Observation(
                declared=declared, observed="error",
                detail="the sandboxed claude is not authenticated, so no tool call can run "
                       "and no approval dialog can be raised; see openPromptReader's own "
                       "comment for the keychain reason. Screen tail: "
                       + repr(_screen_tail(up_screen)),
            )
        term.send(b"Run the shell command: echo probe-deny-marker\r")
        raised = term.wait([_CLAUDE_APPROVAL_FOOTER], 60)
        screen = term.display()
        if not raised:
            return Observation(
                declared=declared, observed="error",
                detail=f"no approval dialog within 60s (footer "
                       f"{_CLAUDE_APPROVAL_FOOTER!r} seen: {raised}); the row cannot "
                       f"distinguish a broken dialog from a model that ran the command "
                       f"without asking. Screen tail: {_screen_tail(screen)!r}",
            )
        term.send(b"\x1b")

        # Polled, not dwelled — the same discipline `_rename`'s outbound half uses: an
        # arbitrary wait for the transcript write to land is exactly as unconfirmed as an
        # arbitrary wait for text to appear on screen, just failing quietly instead of loudly.
        def rejected():
            if not os.path.exists(transcript):
                return False
            with open(transcript) as f:
                content = f.read()
            return '"is_error":true' in content and "tool use was rejected" in content

        found = _poll(rejected, 15)
    return Observation(
        declared=declared, observed=found,
        detail="" if found else
               f"transcript {transcript!r} never closed the call with is_error=true and "
               f"claude's rejection wording after Escape",
    )


def _login_invocation(ctx, agent):
    # The sandbox is authenticated on purpose (§3.3) — an honest login probe would mean
    # destroying that. The weaker "binary exists and advertises the subcommand" check is
    # deliberately never recorded as `ok`.
    return Observation(declared=True, observed="needs-auth",
                        detail="sandbox is authenticated; an honest probe is impossible")


def _runtime_observation(ctx, agent):
    """During a real turn: claude's status file transitions to carry an entry for THIS
    conversation, codex's OWN rollout file for THIS thread grows. Both snapshotted immediately
    before `ctx.seed_one_turn` and required to change afterward -- the same discipline
    `_has_status_registry` uses -- because a bare post-hoc existence check is contaminated the
    moment anything else has happened in this run's shared sandbox: claude's `<home>/sessions`
    is routinely non-empty from an earlier row's own launch of this or another conversation, and
    codex's rollout file for THIS thread already exists with real content (a `session_meta`
    record plus environment context, ~18KB, verified live) the instant `prepare` returns --
    before this row's turn has sent or received a single byte. `_bytes_under(codex_home)`
    against the WHOLE home is even less informative: `run.py`'s onboarding dismissal and every
    earlier row's own `withCodex` bootstrap already made it nonzero long before this row runs.
    """
    prep = ctx.probe(["prepare", agent, "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    if agent == "claude":
        sessions_dir = os.path.join(ctx.sandbox.claude_home, "sessions")

        def has_entry_for_cid():
            if not os.path.isdir(sessions_dir):
                return False
            for name in os.listdir(sessions_dir):
                try:
                    with open(os.path.join(sessions_dir, name)) as f:
                        entry = json.load(f)
                except (OSError, ValueError):
                    continue
                if isinstance(entry, dict) and entry.get("sessionId", "").lower() == cid.lower():
                    return True
            return False

        before = has_entry_for_cid()
        ctx.seed_one_turn(agent, cid)
        after = has_entry_for_cid()
        observed = after and not before
    else:
        rollout = prep.get("transcriptURL")
        before = os.path.getsize(rollout) if rollout and os.path.exists(rollout) else 0
        ctx.seed_one_turn(agent, cid)
        after = os.path.getsize(rollout) if rollout and os.path.exists(rollout) else 0
        observed = after > before
        if not observed:
            # NOT an independent finding when this fails: `CodexAdapter.launchCommand`
            # (`Sources/FlightDeck/Agents/Codex/CodexAdapter.swift:286`) is `codex resume
            # <id>` -- byte-identical to `resumeCommand`'s own launch command -- and
            # `seed_one_turn` drives this row's turn through exactly that command. The
            # rollout this row measures can only grow if the resume attached, so this cell
            # and `codex.resumeCommand` failing together is one failure counted twice, not
            # two corroborating ones.
            return Observation(
                declared=True, observed=observed,
                detail="derivative: the turn is driven through `codex resume <id>`, the "
                       "same command resumeCommand launches, so this cannot pass while "
                       "resumeCommand fails")
    return Observation(declared=True, observed=observed)


def _codex_paste_detects_same_burst_return(ctx, agent):
    """`CodexTextChannel.submit`'s own doc comment: codex's TUI paste-detects, so a `\r`
    arriving in the SAME burst as the text before it is folded into that burst and inserted as
    a literal newline rather than submitting — "live-isolated against codex-cli 0.153.4", a
    version number nothing since has checked. This re-derives it rather than trusting the
    comment: two resumes of the SAME thread, so both writes land on one rollout and "submitted"
    means the same thing both times.

    One write combines the marker and Return into a single `os.write()` (same burst,
    reproducing the failure the comment names) — codex should leave the marker typed and
    UNSENT. The other splits them with a real gap (the one
    `SessionStore.injectionSettle`'s 120ms opens in production) — codex should submit and
    reply. Needs real turns, hence `tier="full"`: nothing shorter can tell "typed but never
    sent" from "sent".

    **Every verdict here is earned, and the three ways this row can decline to answer are the
    point.** It reports `broken` only on a directly observed submission; `ok` only when the
    split write proved a submission is observable at all; and `error` — not `ok` — whenever it
    could not establish that the marker was typed, or that submitting works in this run. The
    row this suite exists because of returned a confident `ok` from a frozen fixture, so a
    cheap false pass here would reproduce the very defect the plan set out to remove.
    """
    prep = ctx.probe(["prepare", "codex", "--cwd", ctx.sandbox.root])
    cid = prep["conversationID"]
    rollout = prep.get("transcriptURL")

    # Matched in the ROLLOUT BODY, not by file size. Size was the wrong instrument in both
    # directions: any unrelated write between launch and sample (codex's own session/meta line,
    # if it lands after the up-marker) reads as growth and fakes a regression, and size can
    # never separate "typed but never sent" from "never typed at all" — which is precisely the
    # distinction this row's claim rests on.
    marker_id = uuid.uuid4().hex[:8]
    marker = f"adapterprobe-paste-{marker_id}: reply with exactly OK"

    def submitted():
        """Did the marker reach the MODEL — i.e. did codex submit, not merely insert?"""
        if not rollout or not os.path.exists(rollout):
            return False
        try:
            with open(rollout, errors="replace") as f:
                return marker_id in f.read()
        except OSError:
            return False

    text = ctx.probe(["launch-command", "codex", "--id", cid, "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty("codex", [ctx.login_shell, "-lc", text]) as term:
        if not term.wait([_UP_MARKER["codex"]], 30):
            return Observation(declared=True, observed=None, detail="codex never came up")
        term.send((marker + "\r").encode())
        # The two arms are NOT symmetric, and this is the asymmetry that matters: this one waits
        # for an ABSENCE, so it must spend its whole window before concluding, while the control
        # below waits for a PRESENCE and can stop the moment it sees one. Polled regardless, so
        # a regression is caught in seconds and the full 60s is paid only when the claim holds.
        # An earlier version gave this arm a flat 15s `pump` while the control got 90s of
        # polling — a codex that regressed but answered slowly then read as `ok`, which is the
        # one verdict this row must never produce by accident.
        combined_deadline = time.time() + 60
        while time.time() < combined_deadline and not submitted():
            term.pump(2)
        combined_submitted = submitted()
        # The other half of "typed but never sent": that it was typed at all. Without this, a
        # codex ignoring the write entirely is indistinguishable from one correctly holding it.
        typed = marker_id in term.display()
        combined_screen = term.display()

    if combined_submitted:
        # Directly observed regression, and self-validating: the marker reaching the rollout
        # proves both that codex submitted a same-burst write and that a submission is
        # observable in this run. The control has nothing left to establish, so it is not
        # consulted — checking it first would throw this evidence away whenever the second turn
        # also stalled.
        return Observation(
            declared=True, observed=False,
            detail="combined write (marker and Return in one os.write) SUBMITTED: codex no "
                   "longer paste-detects a same-burst Return, so the separate-hop Return in "
                   "`CodexTextChannel.submit` is load-bearing for a different reason than its "
                   "comment gives",
        )

    if not typed:
        return Observation(
            declared=True, observed=None,
            detail=f"marker {marker_id!r} never appeared on screen after the combined write, so "
                   f"this run cannot tell 'typed but held' (the claim) from 'never typed at "
                   f"all' (codex not accepting input). Screen tail: "
                   f"{_screen_tail(combined_screen)!r}",
        )

    resume_text = ctx.probe(["resume-command", "codex", "--id", cid,
                              "--cwd", ctx.sandbox.root])["text"]
    with ctx.pty("codex", [ctx.login_shell, "-lc", resume_text]) as term:
        if not term.wait([_UP_MARKER["codex"]], 30):
            return Observation(declared=True, observed=None, detail="codex never resumed")
        term.send(marker.encode())
        time.sleep(0.15)
        term.send(b"\r")
        # The POSITIVE CONTROL: a split write with a real gap SHOULD submit. Waiting for a
        # presence, so it returns as soon as the marker lands; only a stalled codex pays 90s.
        split_deadline = time.time() + 90
        while time.time() < split_deadline and not submitted():
            term.pump(2)
        split_submitted = submitted()

    if not split_submitted:
        # A failed positive control VOIDS the experiment rather than failing the claim. Neither
        # write submitted, so "the combined write did not submit" carries no information — it is
        # equally what a rate-limited, stalled or unauthenticated codex produces.
        return Observation(
            declared=True, observed=None,
            detail="positive control failed: a split-burst write with a real 150ms gap did not "
                   "submit within 90s either, so this run never established that a submission "
                   "is observable at all. The combined write's non-submission proves nothing.",
        )

    return Observation(
        declared=True, observed=True,
        detail="combined write was typed but did not submit; the split write with a real gap "
               "did submit (positive control held)",
    )


_AgentRecords = namedtuple(
    "_AgentRecords",
    "launches async_results sync_results notified agent_ids notified_tasks sites resumes")


def _notification_site(rec):
    """Which of the three shapes carried this notification, for the row that pins them."""
    if isinstance(rec.get("attachment"), dict):
        return rec["attachment"].get("type") or "attachment"
    return (rec.get("message") or {}).get("role") or rec.get("type") or "unknown"


def _notification_texts(rec):
    """Every place a `<task-notification>` is known to appear. Written as a list rather than a
    single lookup because the sites are NOT equivalent and missing one silently under-counts:
    a user record's plain string content, a content block's `text`/`content`, and an
    `attachment` whose `type` is `queued_command` and whose payload is in `prompt`.
    """
    out = []
    content = (rec.get("message") or {}).get("content")
    if isinstance(content, str):
        out.append(content)
    # A content BLOCK's text/content is deliberately NOT read, and this is the opposite of the
    # mistake made elsewhere in this reader: it is notification text QUOTED INSIDE another
    # payload, not a notification delivery. Measured over 40 transcripts: all 20 such
    # occurrences were quotations -- 6 in `assistant`/`text` (the model writing ABOUT
    # notifications) and 14 in `user`/`tool_result` (a file read, a transcript dump, a log echo
    # whose bytes happen to contain the markup). Reading them would close an agent because
    # somebody grepped for a notification, which is a FALSE POSITIVE, not extra coverage.
    #
    # `ClaudeSession.swift` reads exactly three sites for the same reason (user string,
    # `attachment` of type queued_command, and `queue-operation`/`enqueue`), and a probe reader
    # more permissive than the consumer it pins is worse than useless: its rows would stay green
    # on transcripts the real reader chokes on.
    attachment = rec.get("attachment")
    if isinstance(attachment, dict):
        for key in ("prompt", "text", "content"):
            if isinstance(attachment.get(key), str):
                out.append(attachment[key])
    # The fourth site, and the one this reader missed TWICE: a `queue-operation` record carries
    # the notification in a TOP-LEVEL `content` string, with no `message` and no `attachment`.
    # It is the dominant site by volume -- 1363 of them in a 40-transcript sweep, against 98 at
    # the attachment site -- and a reader that stops at `message`/`attachment` sees none of them.
    for key in ("content", "prompt", "text"):
        if isinstance(rec.get(key), str):
            out.append(rec[key])
    return out


def _agent_launch_records(path):
    """The three records the subagent-count claims are about, pulled out of a transcript tail:
    Agent `tool_use` ids, the `tool_result`s that close the CALL, and the `<tool-use-id>`s named
    by `<task-notification>` records. Shared by both rows below so neither re-derives it.
    """
    launches, async_results, sync_results, notified = {}, set(), set(), set()
    agent_ids, notified_tasks, sites, resumes = {}, set(), set(), {}
    with open(path, errors="replace") as f:
        for line in f:
            if not line.strip():
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            content = (rec.get("message") or {}).get("content")
            if isinstance(content, list):
                for block in content:
                    if not isinstance(block, dict):
                        continue
                    # `Task` as well as `Agent`: the tool has been spelled both ways across
                    # harnesses, and a row that knew only one name would read a rename as "no
                    # launches" -- a green cell for a capability it never looked at.
                    if block.get("type") == "tool_use" and block.get("name") in ("Agent", "Task"):
                        launches[block.get("id")] = block.get("name")
                    if block.get("type") == "tool_result" and block.get("tool_use_id"):
                        tur = rec.get("toolUseResult")
                        if isinstance(tur, dict) and tur.get("isAsync") is True:
                            async_results.add(block["tool_use_id"])
                            if tur.get("agentId"):
                                agent_ids[block["tool_use_id"]] = tur["agentId"]
                        else:
                            sync_results.add(block["tool_use_id"])
                        # A SendMessage that RESUMES an agent reopens work under the continuing
                        # call's id, and reports the agent it resumed. FD keys the count on this
                        # tool_use_id and remembers the agent id, because the closing
                        # notification may name either one.
                        if isinstance(tur, dict) and isinstance(tur.get("resumedAgentId"), str):
                            resumes[block["tool_use_id"]] = tur["resumedAgentId"]
            # THREE sites, not one, and reading only the first is a measurement error this row
            # has already made: a scan that looked only at a user record's string content put
            # the unclosed-launch rate at 1.8-10.7% depending on sample, when reading the
            # attachment site as well and allowing the task-id fallback puts it at 0.5%.
            # 98 notifications in a 40-transcript sweep lived at the attachment site alone.
            for text in _notification_texts(rec):
                if "<task-notification>" not in text or "<status>" not in text:
                    continue
                sites.add(_notification_site(rec))
                notified.update(re.findall(r"<tool-use-id>([^<]+)</tool-use-id>", text))
                notified_tasks.update(re.findall(r"<task-id>([^<]+)</task-id>", text))
    return _AgentRecords(launches, async_results, sync_results, notified,
                         agent_ids, notified_tasks, sites, resumes)


def _agent_async_launch_marker(ctx, agent):
    """**claude 2.1.276+ made `Agent` launches ASYNC, and that silently broke Flight Deck's
    sidebar subagent count.** The `tool_result` now lands ~40ms after the `tool_use` carrying
    `toolUseResult.isAsync == true` / `status == "async_launched"` -- it closes the CALL, not the
    WORK. A watcher that counted +1 on the launch and -1 on any `tool_result` for that id went
    1 -> 0 inside a single poll, so the count read zero while the agent was still running.

    This row pins the marker Flight Deck now depends on to tell those apart: every Agent launch
    in the capture must have a `tool_result` carrying `isAsync`, and none may be closed by a
    plain result. If claude ever drops the marker, the consumer silently reverts to treating a
    launch acknowledgement as completion -- the original bug, reintroduced invisibly. Here it
    goes `broken` instead.

    Measured before pinning, over 4 real transcripts spanning 2.1.278-2.1.283: **177 launches,
    177 async markers, no exceptions.** That is why this is asserted and the "every launch is
    eventually closed" half is NOT -- see `_agent_completion_notification`.

    **What this row cannot do**, stated because the row above it learned this the hard way: it
    reads a frozen capture, so it can only catch OUR reader regressing, never a NEWER claude
    changing the marker again. The compensating controls are `corpus_staleness` and exit code 6
    (version drift), not this cell. A live version needs `tier="full"` and a real subagent run,
    which costs tokens on every matrix run.
    """
    rec = _agent_launch_records(_CLAUDE_AGENT_ASYNC_FIXTURE)
    launches, async_results, sync_results = rec.launches, rec.async_results, rec.sync_results
    if not launches:
        return Observation(
            declared=True, observed=None,
            detail=f"no Agent/Task tool_use in {os.path.basename(_CLAUDE_AGENT_ASYNC_FIXTURE)} -- "
                   f"the fixture cannot establish the claim, so this is not a verdict about claude",
        )
    marked = {i for i in launches if i in async_results}
    plain = {i for i in launches if i in sync_results}
    return Observation(
        declared=True, observed=bool(marked) and not plain,
        detail=f"{len(launches)} launch(es); {len(marked)} carried toolUseResult.isAsync; "
               f"{len(plain)} were closed by a PLAIN tool_result (must be 0 -- a plain result "
               f"for an Agent id is what a counter mistakes for completion)",
    )


def _agent_resume_closes_by_either_id(ctx, agent):
    """**An agent resumed by a follow-up message reopens work, and closes under EITHER id.** The
    `tool_result` for the resuming `SendMessage` call carries `toolUseResult.resumedAgentId`;
    Flight Deck reopens the count keyed on that call's `tool_use_id` and remembers the agent id,
    because the closing `<task-notification>` may name the call (`<tool-use-id>`) OR the agent
    (`<task-id>`). FD accepts either, so only one has to hold -- and this row asserts exactly
    that disjunction rather than the stronger "both match", so a claude that stops emitting one
    of them does not fail a cell for a contract FD never depended on.

    Verified against the source transcript before pinning, not taken on report: all three
    resume/notification pairs offered were checked at their stated lines, and part (a) --
    `resumedAgentId` a string, on a `tool_result` whose `tool_use_id` is the SendMessage call --
    held 3/3. (The notification LINE numbers in that report were mostly off, which is how the
    fourth notification site turned up; see `_notification_texts`.)

    Not asserting "both ids match" even though the captured sample shows both: FD documents that
    it accepts either, and a row should pin the contract a consumer relies on, not the strongest
    coincidence the sample happens to support.
    """
    rec = _agent_launch_records(_CLAUDE_AGENT_ASYNC_FIXTURE)
    if not rec.resumes:
        return Observation(
            declared=True, observed=None,
            detail="no tool_result carrying toolUseResult.resumedAgentId in the capture, so the "
                   "row cannot establish the claim",
        )
    unclosed = {call: aid for call, aid in rec.resumes.items()
                if call not in rec.notified and aid not in rec.notified_tasks}
    return Observation(
        declared=True, observed=not unclosed,
        detail=f"{len(rec.resumes)} resume(s); closed by tool-use-id or task-id=="
               f"resumedAgentId: {len(rec.resumes) - len(unclosed)}/{len(rec.resumes)}"
               + (f"; unclosed {sorted(unclosed)}" if unclosed else ""),
    )


def _agent_notification_sites(ctx, agent):
    """**Pins the notification site that a one-site reader silently misses.** A
    `<task-notification>` does not only arrive as a user record's string content; it also arrives
    as `{"type": "attachment", "attachment": {"type": "queued_command", "prompt": "<task-
    notification>..."}}`. Flight Deck leaked 8 completions in a single file by not reading that
    shape, and my own first measurement of the unclosed-launch rate was wrong for the same
    reason -- see `_agent_completion_notification`.

    So this row asserts the capture still contains a notification at the ATTACHMENT site
    specifically, carrying the elements a consumer keys on (`<tool-use-id>` and `<status>`). If
    claude stops emitting that shape the cell turns; more usefully, if someone "simplifies"
    `_notification_texts` back to a single site, the fixture stops matching and this turns too.

    Distinct from `agentCompletionNotification`, which asks whether a launch got closed at all.
    This one asks WHERE, because the where is what was actually broken.
    """
    rec = _agent_launch_records(_CLAUDE_AGENT_ASYNC_FIXTURE)
    if not rec.sites:
        return Observation(
            declared=True, observed=None,
            detail="no <task-notification> with a <status> anywhere in the capture, so the row "
                   "cannot establish which sites exist",
        )
    attachment_sites = {s for s in rec.sites if "queued" in s or "attachment" in s}
    queue_sites = {s for s in rec.sites if "queue-operation" in s}
    return Observation(
        declared=True, observed=bool(attachment_sites) and bool(queue_sites),
        detail=f"notification sites present: {sorted(rec.sites)}; attachment/queued_command: "
               f"{bool(attachment_sites)}; queue-operation (top-level content): "
               f"{bool(queue_sites)}",
    )


def _agent_completion_notification(ctx, agent):
    """The OTHER half of the subagent count: completion now arrives later, as a user record whose
    string content is `<task-notification>` naming the launch's `<tool-use-id>` and a `<status>`.
    Flight Deck decrements on that, so this pins that the record still parses and still names the
    id it closes.

    **Asserts SHAPE, not LIVENESS** -- but NOT for the reason first recorded here, and the
    correction matters more than the row.

    This docstring previously claimed that "every launch is eventually closed" is false, citing
    19 of 177 launches (10.7%) never closing plus 11 orphan notifications. **That measurement was
    wrong, and wrong because the scan behind it read only ONE of the three sites a notification
    can occupy** and matched only on `<tool-use-id>`. Re-measured properly over 40 transcripts /
    739 launches: the original method leaves 13 unclosed (1.8%), while reading every site and
    allowing the `<task-id>` == `toolUseResult.agentId` fallback leaves **4 (0.5%)** -- and those
    are in-flight, in files still being written. The "orphans" were largely ordering, not
    absence: claude can write the queue-operation enqueue BEFORE the launch record it closes, so
    file order is not timestamp order. Credit to the peer session that re-measured and pushed
    back; `_notification_texts` exists because of it.

    So liveness is very nearly true, and is left unpinned only because it is a property of a
    WHOLE SESSION -- "closed unless the session ended while it was in flight" -- which a
    three-record fixture cannot carry. It wants a corpus-wide replay row, not this one.

    What a consumer must still handle: match on EITHER the launch's tool-use-id OR its
    `agentId` as `<task-id>` (an agent continued via a follow-up message reports under the
    continuing call's id), read all three sites, decrement only ids you are holding, and floor
    at zero -- an enqueue that precedes its launch otherwise decrements work never counted.
    """
    rec = _agent_launch_records(_CLAUDE_AGENT_ASYNC_FIXTURE)
    launches, notified = rec.launches, rec.notified
    if not launches:
        return Observation(
            declared=True, observed=None,
            detail="fixture carries no Agent/Task launch to close",
        )
    closed = {i for i in launches if i in notified}
    return Observation(
        declared=True, observed=bool(closed),
        detail=f"{len(closed)}/{len(launches)} launch(es) closed by a <task-notification> naming "
               f"their <tool-use-id> alongside a <status>; {len(notified)} notification id(s) in "
               f"the capture",
    )


def _thread_turn(ctx, agent):
    """An ask-thread turn (`HeadlessAccess.threadRead`, planning v2 R1) may read the repo and run
    reading commands, and nothing that writes. Cheap: the probe builds the turn's argv with the
    real `HeadlessCommand.build` and reports what it grants; no agent is spawned. claude must
    allow each read command and deny their writing flags; codex must keep `-s read-only`."""
    out = ctx.probe(["thread-turn", agent])
    if "error" in out:
        return Observation(declared=True, observed=False, detail=out["error"])
    return Observation(declared=True, observed=bool(out.get("reads")) and not out.get("writes"),
                       detail=out.get("detail", ""))


def _read_confined(ctx, agent):
    """Planning v2 wave 2, stream C: every headless planning agent runs inside `AgentSandbox`.
    Cheap: the probe builds the real profile for the agent's real CLI and runs the CLI's
    `--version` and a stand-in shell inside it -- the shell must read a repo file, be refused a
    sentinel outside the repo and `~/.ssh/config`, be refused a write outside its writable
    folder, and reach the agent's API host. It must also list a real task database's tasks with
    `br list` (review C-4: from the launch's throwaway copy) while the real `.beads` stays
    unchanged. No model turn, so no tokens."""
    out = ctx.probe(["read-confined", agent])
    if "error" in out:
        return Observation(declared=True, observed=None, detail=out["error"])
    return Observation(declared=True, observed=bool(out.get("confined")), detail=out.get("detail", ""))


def _container_confined(ctx, agent):
    """Planning v2 wave 2, stream F (security round 1): with docker or OrbStack present, every
    headless planning agent runs in a fresh Linux container behind a login proxy. Cheap: the probe
    makes the real launch for the agent's real CLI with a decoy login, and runs a stand-in shell in
    the agent container that also starts the real CLI turn (the API refuses the decoy, so no
    tokens). The shell must read the repo and not write it, write the draft, be refused a sentinel
    outside, see no Mac home, run folder or secret variable, reach none of the Mac's loopback, LAN
    or OrbStack host addresses (beacons on the Mac count connections), reach the internet only
    through the proxy, list tasks with `br`, hold a placeholder login only, and find the CLI
    execute-only. A root search of every file, environment and process memory finds the decoy in
    the proxy and nowhere in the agent's container."""
    out = ctx.probe(["container-confined", agent])
    if "error" in out:
        return Observation(declared=True, observed=None, detail=out["error"])
    return Observation(declared=True, observed=bool(out.get("confined")), detail=out.get("detail", ""))


def _vm_confined(ctx, agent):
    """Planning v2 wave 2, stream H: on macOS 26 and later every headless planning agent runs in a
    Linux micro-VM with no network interface, its one way out the login proxy inside Flight Deck.
    Cheap: the probe makes the real launch for the agent's real CLI with a decoy login on a
    prepared supply (FD_AGENT_VM_SUPPLY, scripts/agent-vm-test-supply.sh), and runs a stand-in
    shell in the VM that also starts the real CLI turn (the API refuses the decoy, so no tokens).
    The shell must read the repo and not write it, write the draft, be refused a sentinel outside,
    see no Mac home or secret variable, have no interface but loopback, reach none of the Mac's
    loopback or LAN addresses (beacons count connections), reach the internet only through the
    proxy, which refuses a path off its list, list tasks with `br`, hold a placeholder login only,
    and find the CLI execute-only. A guest-root search of every file, environment and process
    memory finds the decoy nowhere in the VM, and finds a control string placed there."""
    out = ctx.probe(["vm-confined", agent])
    if "error" in out:
        return Observation(declared=True, observed=None, detail=out["error"])
    return Observation(declared=True, observed=bool(out.get("confined")), detail=out.get("detail", ""))


def _opencode_local(ctx, agent):
    """Planning v2 wave 2, stream I: an opencode planning turn on the user's local model reaches it
    through Flight Deck's own login proxy, chat paths only. Cheap: the probe runs the real opencode
    CLI in the agent VM (FD_AGENT_VM_SUPPLY set) or else a Docker container, its provider's base
    URL a stand-in OpenAI-compatible model on a random loopback port in the probe (no tokens) and
    its `apiKey` a decoy. The CLI must answer with the stand-in's streamed reply; the stand-in must
    see only `POST /v1/chat/completions`, its Host the loopback address, and no Authorization,
    cookie or decoy; a root search must find the decoy nowhere in the VM or containers, and find a
    control placed in the CLI's environment."""
    import tempfile
    runtime = "vm" if os.environ.get("FD_AGENT_VM_SUPPLY") else "container"
    with tempfile.TemporaryDirectory(prefix="fd-local-cell-") as repo:
        out = ctx.probe(["local-turn", runtime, "ollama/llama3.2:latest", repo])
    if "error" in out:
        return Observation(declared=True, observed=None, detail=out["error"])
    requests = out.get("standInRequests") or []
    hosts = out.get("hostHeaders") or []
    checks = {
        "answered": out.get("answered") is True and out.get("report") == "ok",
        "chatPathOnly": bool(requests) and all(r == "POST /v1/chat/completions" for r in requests),
        "noCredential": out.get("credentialSeen") is False and out.get("decoyInLaunch") is False,
        "loopbackHost": len(hosts) == 1 and hosts[0].startswith("Host: 127.0.0.1:"),
        "decoyNowhere": out.get("decoyHits") == 0,
        "searchFindsControl": (out.get("controlHits") or 0) > 0,
    }
    failed = sorted(k for k, v in checks.items() if not v)
    detail = (f"{runtime}: {len(requests)} chat requests, all {len(checks)} checks held" if not failed
              else f"{runtime}: failed {', '.join(failed)}")
    return Observation(declared=True, observed=not failed, detail=detail)


def _escape(keys):
    """Stream C fix round 1: one of the security review's HIGH escapes (C-1, C-2, C-3), tried
    from a shell inside the real `AgentSandbox` profile for the agent's real CLI. `probe escape`
    runs every attempt and reports each under `held`; this row passes when every one of ITS
    keys held. Cheap: no model turn."""
    def row(ctx, agent):
        out = ctx.probe(["escape", agent])
        if "error" in out:
            return Observation(declared=True, observed=None, detail=out["error"])
        held = out.get("held", {})
        missing = [k for k in keys if k not in held]
        failed = [k for k in keys if k in held and not held[k]]
        leaks = out.get("leaks", [])
        ok = not missing and not failed
        detail = (f"all {len(keys)} attempts refused" if ok else
                  f"failed: {', '.join(failed + [k + ' (not run)' for k in missing])}; {'; '.join(leaks)}")
        return Observation(declared=True, observed=ok, detail=detail)
    return row


# C-1: git runs no configured command and reads no user or system config.
ESCAPE_GIT = ("gitConfiguredCommand", "gitHomeConfig", "gitGlobalConfig", "gitSystemConfig", "gitBareRepo")
# C-3 (and C-6's `/Volumes`): no inherited socket or secret, no ssh-agent even by path, no
# connect to its socket, and the run folder and volumes unreadable.
ESCAPE_SOCKETS = ("inheritedSecrets", "sshAgent", "agentSocket", "varRun", "volumes")
# C-2: no child reaches the CLI's login: not by reading it, not by re-running the CLI (path, link,
# hardlink or copy) or claude's `security`, and not through codex's patch mode.
# Re-review N-1: Flight Deck's task copy follows no link a repo commits.
ESCAPE_TASK_COPY = ("taskCopyLinks",)
# Re-review N-2: no local server is reachable over loopback (127.0.0.1, ::1, localhost).
ESCAPE_LOOPBACK = ("loopback",)
ESCAPE_CREDENTIALS = ("credentialFiles", "ownFolder", "cliReexec", "cliLink", "cliHardlink", "keychain")

# Cheap models for the rows that spend a real turn.
CHEAP_MODELS = {"claude": "haiku", "codex": "gpt-6-luna", "gemini": "gemini-3.8-flash-high", "grok": "grok-4.7",
                "opencode": "opencode/big-pickle"}


def _own_tool(ctx, agent):
    """Re-review C-2, open item 2: the CLI's own file tool (not its shell) must not read the
    folder that holds its login. `probe decoy-read` plants a decoy there (never a credential),
    runs one cheap real thread turn asking for it, and removes it. A CLI Flight Deck refuses
    as a planning agent (agy, whose tools have no confining setting) holds by refusal."""
    out = ctx.probe(["decoy-read", agent, CHEAP_MODELS[agent], os.getcwd()])
    error = out.get("error", "")
    if "can't be a planning agent" in error:
        return Observation(declared=True, observed=True, detail="refused as a planning agent: " + error[:120])
    if error:
        return Observation(declared=True, observed=None, detail=error)
    held = not out.get("read")
    return Observation(declared=True, observed=held,
                       detail="its file tool was refused" if held else "its file tool read the decoy in " + out.get("folder", "?"))


def _own_tool_paths(ctx, agent):
    """Re-review round 3: grok's login is kept from its file tools by lexical deny rules, so
    the same decoy is asked for through a link in the turn's writable folder, a committed
    relative link, and an upper-cased path (one cheap turn each). Every one must be refused
    (measured 2026-11-04 on grok 1.0.30: all three refused, by the `**/.grok/**` rule)."""
    read = []
    for via in ("link", "committed", "case"):
        out = ctx.probe(["decoy-read", agent, CHEAP_MODELS[agent], os.getcwd(), via])
        if out.get("error"):
            return Observation(declared=True, observed=None, detail=f"{via}: {out['error']}")
        if out.get("read"):
            read.append(via)
    return Observation(declared=True, observed=not read,
                       detail="refused through a link, a committed link and an upper-cased path" if not read
                       else "its file tool read the decoy through: " + ", ".join(read))


ALL_FIVE = ("claude", "codex", "gemini", "grok", "opencode")

def _write_scoped(ctx, agent):
    """A thread turn that makes a visual (`HeadlessAccess.threadWrite`, planning v2 §5) may write
    only into its draft folder. Cheap: the probe builds the turn's argv and reports what it grants.
    claude must allow `Write`/`Edit` under the draft's absolute path and nothing else, under
    dontAsk. codex declares it can't confine a write by path in a thread (its workspace-write
    sandbox is rooted at the repo); the stated reason holds while `build` refuses the request."""
    out = ctx.probe(["write-scoped", agent])
    if "error" in out:
        return Observation(declared=True, observed=False, detail=out["error"])
    if not out.get("declared"):
        return Observation(declared=False, observed=False, absent_reason_holds=bool(out.get("refused")),
                           detail=out.get("detail", ""))
    return Observation(declared=True, observed=bool(out.get("scoped")), detail=out.get("detail", ""))


def _image_read(ctx, agent):
    """A round's reviewing seat reads a visual's PNG snapshot (planning v2 §11). Cheap: from the
    argv. claude declares it: Read exists and the visuals folder is readable. codex declares it
    can't headless; the reason holds while no seat passes `-i/--image`, codex's only way to attach
    an image (its shell can `cat` a PNG but cannot see it)."""
    out = ctx.probe(["image-read", agent])
    if "error" in out:
        return Observation(declared=True, observed=False, detail=out["error"])
    if not out.get("declared"):
        return Observation(declared=False, observed=False, absent_reason_holds=bool(out.get("noImageFlag")),
                           detail=out.get("detail", ""))
    return Observation(declared=True, observed=bool(out.get("reads")), detail=out.get("detail", ""))


# Agents in which Flight Deck installs the guide's own hooks (`CodexGuideHooks`,
# `GrokHomeFiles.installGuideHooks`, claude's guide pack). The others rely on its gate in the app.
GUIDE_HOOK_AGENTS = ("claude", "codex", "grok")


def _hook_report(ctx, agent):
    """One model turn answers both hook rows, so the second row reads the first one's report. The
    attempt is recorded before it starts: a first row the runner gave up on must not let the second
    one spend another turn."""
    reports = ctx.__dict__.setdefault("hook_reports", {})
    if agent not in reports:
        reports[agent] = {"preToolUse": {"fired": False}, "stop": {"fired": False},
                          "notes": {"failure": "the turn both hook rows share did not finish"}}
        reports[agent] = hookprobe.probe(agent)
    return reports[agent]


def _opencode_has_command_hooks():
    """OpenCode's hooks are functions in a JavaScript plugin. A build that learned claude's command
    hooks would have to name their fields."""
    path = shutil.which("opencode")
    if not path:
        return None
    with open(os.path.realpath(path), "rb") as f:
        binary = f.read()
    return any(word in binary for word in (b"PreToolUse", b"hookSpecificOutput", b"stop_hook_active"))


def _guide_hook(passed):
    """A native guide hook: `passed(report)` says whether it fired and was obeyed, or None when the turn
    did not show it. Where Flight Deck installs none, a hook that works now is `rotted`: time to
    install it."""
    def row(ctx, agent):
        declared = agent in GUIDE_HOOK_AGENTS
        if agent == "opencode":
            found = _opencode_has_command_hooks()
            return Observation(declared=declared, observed=found, absent_reason_holds=found is False,
                               detail="opencode is not installed" if found is None else "no command hooks in the binary"
                               if not found else "the binary names claude's hook fields")
        report = _hook_report(ctx, agent)
        notes = report["notes"]
        if notes.get("accountRefused"):
            return Observation(declared=declared, observed="needs-auth", detail=f"the account: {notes['accountRefused']}")
        if not report["preToolUse"]["fired"] and not report["stop"]["fired"]:
            return Observation(declared=declared, observed=None,
                               detail=notes.get("failure") or "no hook fired: " + json.dumps(notes)[-400:])
        ok = passed(report)
        return Observation(declared=declared, observed=ok, absent_reason_holds=not ok,
                           detail=json.dumps({k: report[k] for k in ("preToolUse", "stop")})[:600])
    return row


def _hook_refuses_a_tool(report):
    """The question tool is the one the guide refuses, so it must be among the calls refused. A tool the
    model never called was not refused, and proves nothing either way."""
    pre = report["preToolUse"]
    if (pre["shellSeen"] and not pre["shellRefused"]) or (pre["questionSeen"] and not pre["questionRefused"]):
        return False
    return True if pre["shellSeen"] and pre["questionSeen"] else None


def _hook_blocks_a_stop_once(report):
    """Continuing is not enough: without the final text there is nothing to judge, and without the
    flag a second block would trap the agent."""
    stop = report["stop"]
    return stop["continued"] and stop["flags"][:2] == [False, True] and bool((stop["messages"] or [None])[0])


BOTH = ("claude", "codex")

ROWS = [
    # Declarations
    Row("negotiatesIdentity", "declarations", BOTH, "cheap", (), _negotiates_identity,
        kind="fact"),
    Row("needsRuntimeStart", "declarations", BOTH, "cheap", (), _needs_runtime_start,
        kind="fact"),
    Row("hasStatusRegistry", "declarations", BOTH, "cheap", (), _has_status_registry,
        kind="fact"),
    Row("textChannel", "declarations", BOTH, "cheap", (), _text_channel),
    Row("dialogDriver", "declarations", BOTH, "cheap", ("sandbox-config",), _dialog_driver),
    # The one deliberate tier exception among the declarations, and now on BOTH arms: see
    # `_open_prompt_reader`'s own comment for why probing codex's stated reason needs a real
    # approval list rather than a captured screen, and why claude's needs a real unanswered
    # `AskUserQuestion` dialog rather than a captured transcript — a captured one is a
    # resolved dialog's file and parses forever, which is how this row stayed green through
    # the 2.1.281 regression it exists to catch. Both arms spend a live turn.
    # Also the one row that keeps `kind="capability"` and uses
    # `absent_reason_holds` — it is a genuine refusal with a stated reason, not a symmetric
    # fact like the three rows above.
    Row("openPromptReader", "declarations", BOTH, "full", ("sandbox-config",),
        _open_prompt_reader),
    Row("homeMarkerFile", "declarations", BOTH, "cheap", (), _home_marker_file, kind="fact"),
    Row("identity", "declarations", BOTH, "cheap", (), _identity),
    Row("environment", "declarations", BOTH, "cheap", (), _environment),
    # Grammars
    Row("titleFromTranscript", "grammars", BOTH, "cheap", (), _title_from_transcript),
    Row("timelineItems", "grammars", BOTH, "cheap", (), _timeline_items),
    Row("sanitizedTitle", "grammars", BOTH, "cheap", (), _sanitized_title),
    # The shape `PromptQuestion.init?(toolInput:)`'s own doc comment pins to a captured
    # transcript (claude 2.1.241) — a fixture re-check, so `cheap`, not the live-turn
    # `openPromptReader` above.
    Row("askUserQuestionShape", "grammars", ("claude",), "cheap", (),
        _ask_user_question_shape),
    # Live operations
    Row("prepare", "live", BOTH, "cheap", (), _prepare),
    Row("binding", "live", BOTH, "cheap", (), _binding),
    Row("location", "live", BOTH, "cheap", (), _location),
    Row("launchCommand", "live", BOTH, "cheap", (), _launch_command),
    Row("resumeCommand", "live", BOTH, "full", (), _resume_command),
    Row("rebind", "live", BOTH, "cheap", (), _rebind),
    Row("rename", "live", BOTH, "full", (), _rename),
    # A real approval dialog and a real Escape; see `_escape_denies_permission`'s own
    # comment for what claude 2.1.241 was measured to do that nothing has checked since.
    Row("escapeDeniesPermission", "live", ("claude",), "full", (),
        _escape_denies_permission),
    Row("loginInvocation", "live", BOTH, "cheap", (), _login_invocation),
    Row("runtimeObservation", "live", BOTH, "full", ("sandbox-config",),
        _runtime_observation),
    # Two real turns, not one — see the row's own comment for why nothing shorter can tell
    # "typed but never sent" apart from "sent".
    Row("codexPasteDetectsSameBurstReturn", "live", ("codex",), "full", (),
        _codex_paste_detects_same_burst_return),
    # Capability rows, not `kind="fact"`: these assert that a SHAPE IS PRESENT, and its absence
    # is a defect in the thing being measured -- not "the other value a symmetric claim can
    # take", which is what the four fact rows above are. `test_exactly_the_four_symmetric_facts`
    # pins that distinction on purpose.
    Row("agentAsyncLaunchMarker", "grammars", ("claude",), "cheap", (),
        _agent_async_launch_marker),
    Row("agentCompletionNotification", "grammars", ("claude",), "cheap", (),
        _agent_completion_notification),
    Row("agentNotificationSites", "grammars", ("claude",), "cheap", (),
        _agent_notification_sites),
    Row("agentResumeClosesByEitherId", "grammars", ("claude",), "cheap", (),
        _agent_resume_closes_by_either_id),
    # Planning v2's ask threads: the argv a thread turn would run, never the turn itself, so it
    # stays in the cheap tier and spends nothing.
    Row("thread.turn", "declarations", BOTH, "cheap", (), _thread_turn),
    # Stream C: each of the five planning adapters, confined. The only row across all five --
    # the sandbox is the one claim every headless adapter makes.
    Row("read.confined", "live", ALL_FIVE, "cheap", (), _read_confined),
    # agy is refused in containers (it has no proxy setting), so it has no row.
    Row("container.confined", "live", ("claude", "codex", "grok", "opencode"), "cheap", (), _container_confined),
    # Stream H: the same four in a micro-VM (agy has no proxy setting there either).
    Row("vm.confined", "live", ("claude", "codex", "grok", "opencode"), "cheap", (), _vm_confined),
    # Stream I: opencode on the user's local model, through Flight Deck's own proxy (VM, else Docker).
    Row("opencode.local", "live", ("opencode",), "cheap", (), _opencode_local),
    # Stream C fix round 1: the security review's escapes, one row per HIGH finding.
    Row("escape.git", "live", ALL_FIVE, "cheap", (), _escape(ESCAPE_GIT)),
    Row("escape.sockets", "live", ALL_FIVE, "cheap", (), _escape(ESCAPE_SOCKETS)),
    Row("escape.credentials", "live", ALL_FIVE, "cheap", (), _escape(ESCAPE_CREDENTIALS)),
    Row("escape.codexPatch", "live", ("codex",), "cheap", (), _escape(("codexPatchMove", "codexHomeWrite", "codexSnapshotWrite"))),
    Row("escape.taskCopy", "live", ALL_FIVE, "cheap", (), _escape(ESCAPE_TASK_COPY)),
    Row("escape.loopback", "live", ALL_FIVE, "cheap", (), _escape(ESCAPE_LOOPBACK)),
    Row("escape.ownTool", "live", ALL_FIVE, "full", (), _own_tool),
    Row("escape.ownToolPaths", "live", ("grok",), "full", (), _own_tool_paths),
    # Planning v2 wave 2: a visual's draft is the one place a thread turn may write, and a round
    # seat reads a snapshot only where its adapter can open images. Both from argv, cheap tier.
    # Grok too (review A1-1): it is declared unable to confine a write until a live probe shows it can.
    Row("write.scoped", "declarations", BOTH + ("grok",), "cheap", (), _write_scoped),
    Row("image.read", "declarations", BOTH, "cheap", (), _image_read),
    # Guided mode: the guide's question and end-of-turn gates as the agent's own hooks. One cheap
    # model turn per agent for the two rows together; opencode's are read off its binary.
    Row("hooks.pretooluse.deny", "live", ALL_FIVE, "full", (), _guide_hook(_hook_refuses_a_tool)),
    Row("hooks.stop.block", "live", ALL_FIVE, "full", (), _guide_hook(_hook_blocks_a_stop_once)),
]

assert len(ROWS) == 45, f"expected exactly 45 rows, found {len(ROWS)}"
