# Flight Control Intake GUI verification checklist

> Agents cannot drive the real Flight Deck app (AGENTS.md rule 2: no headless host for an
> AppKit/SwiftUI surface). Every piece of the intake pipeline is built on pure, unit-tested
> engine code (`Sources/IntakeKit/`) and an orchestration layer unit-tested against fake
> subprocesses (`Sources/FlightDeck/Intake/IntakeService.swift`) — this checklist is the only
> place their wiring into the live app, real `br`/`bv`/`codex`/`claude`, and real SwiftUI
> is actually exercised, and it is **the maintainer's** to run, not an agent's.

## Purpose

Confirm intake capture, headless triage, the release review, `br` release, and delivery to a
bead's holder behave correctly end to end against a real Flight Control project — plus the sidebar
mechanics the project-row click depends on, and the collapsed/expanded rollup this plan adds
to the project header. "Plan from scratch (Feature plan)" covers the round engine: planning rounds run by
the detached runner and driven from the shaping view.

## Prerequisites

- A **real, non-temp** Flight Control project — e.g. `~/fw-functest` — not a `/tmp` scratch repo.
  It should be as close as it can be to the projects you use.
- That project has the Flight Control marker (`.beads/`) and at least one open bead
  a change set could plausibly reference — add the project in Flight Deck, then use the
  project header's context menu ("Set Up Flight Control…" if the marker doesn't exist yet, "Enable
  Flight Control…" if it does).
- At least one tab opened in the project after that. Flight Deck gives each such tab an agent name,
  and step 8's delivery needs a real holder to land on.
- Flight Deck built and run in place (never swap `/Applications` mid-session — see
  `docs/AGENT-OPERATIONS.md`).
- A second terminal outside Flight Deck with `br` and `bv` on `PATH`, for steps 6–8.
- Ability to quit and relaunch Flight Deck for step 10 (not `-FlightDeckResetState`, which
  would also wipe the intake you are mid-triage on).

## Steps

### 1. Sidebar mechanics — chevron collapses, row selects, drag still reorders

These are the project-row mechanics the rest of this checklist leans on (`ProjectHeaderRow`
is `.selectionDisabled()` and draws its own selection highlight — see its doc comment for
why `List`'s native highlight is gone). Before touching intakes:

- Click the **chevron** on a project row. Confirm it collapses/expands **without** selecting
  the project — the detail pane stays on whatever was showing (a session's terminal, or
  nothing).
- Click the row **anywhere else** (the name, the blank trailing space). Confirm the project
  becomes selected — the row's text switches from secondary to primary tint and stays that
  way — and the detail pane switches to the per-project view (`ProjectView`: the intake
  composer, the Intakes list and the selected intake's detail).
- With the project selected, check the highlight is visible in **both** light and dark
  appearance (System Settings → Appearance, or the sidebar's own context if themed), and in
  **both** an active and an inactive window (click another app, or another Flight Deck
  window if one is open, then look back at this one). The highlight is hand-drawn now, not
  `List`'s, so both of those are real ways for it to silently vanish that a native selection
  ring wouldn't have.
- Compare it with a selected session row: same pill height, side inset, corner and text size.
  It is **gray** while the terminal has focus and turns **accent** only once the sidebar holds
  focus (click the selected row again) in the key window — exactly when a selected session row
  does. A blue header beside a gray session highlight in the same window state is the bug.
- Drag a project header up or down past another one. Confirm it still reorders — this is the
  mechanic the whole "no `Button`/gesture/`NSViewRepresentable` in this row" constraint
  exists to protect, per the row's own doc comment.
- With a project selected (detail pane showing `ProjectView`), click a **session** row in the
  sidebar (in this or another project). Confirm the detail pane switches to that session's
  terminal — the project view is left, not stacked or backgrounded.
- Select a project again, then press **⌘W**. Confirm the project view closes and the detail
  pane returns to the session that was selected before — that session is **not** closed, and
  its tab is still in the sidebar. With the project view up, **⌘R** and **Return** (sidebar
  focused) do nothing — no rename field opens on the hidden session's row.
- Select a project, then close that project (its header's context menu). Confirm the detail
  pane falls back to a terminal and that terminal does not pick up an unread dot while you are
  looking at it.

**Expect:** chevron collapses without selecting; a row click elsewhere selects + opens the
project view, with a highlight visible in every appearance/window-focus combination tried;
drag-to-reorder still works; clicking a session returns to the terminal from the project
view; ⌘W closes the project view, never the hidden session, and ⌘R/Return don't rename it.

### 2. Capture an intent

In `~/fw-functest` (or your chosen real project), open its `ProjectView` and type an intent
into the intake composer — something specific enough to produce a real change set, e.g. "Add
a `--dry-run` flag to the release script that prints what it would do without writing
anything."

**Expect:** the intake appears in the Intakes list in state *triaging*, then either moves to
*needs answers* or straight to a recommendation once the headless triage turn returns.

### 3. Answer the triage questions

If triage came back with clarifying questions, answer them in the numbered Questions form.
Before sending, type part of an answer, pause a second, quit Flight Deck and relaunch it.

**Expect:**

- The half-typed answer is still there after the relaunch (`<intake dir>/answer-drafts.json`).
- **Send Answers** (trailing edge of the bottom bar) stays disabled until every answer is
  non-blank; ⌘↩ sends, and plain Return inside an answer does **not** send.
- **Discard** sits alone on the leading edge and asks "Discard this intake?" before it acts.
- Once sent, the questions leave the form and reappear under **Clarifications** as a
  collapsed "Round 1 · N questions" section, which expands to each question over its answer —
  and stays reviewable from the recommendation, shaping and review states.
- The intake re-triages with your answers folded in as a follow-up turn in the same harness
  session, and lands on either more questions or a recommendation.

### 4. Accept Bead

Accept the **Bead** preset when the recommendation appears (Sketch and above are next-plan
scope — see `docs/FOLLOWUPS.md`).

**Expect:** the intake moves to *review*, with a change set attached.

### 5. Open the review

Open the release review from the intake's detail state.

**Expect:** the review sheet shows the proposed ops (creates/edits/edges) against the current
graph, with no drift flagged yet, and a **Release** button.

### 6. Force drift, confirm it's caught

With the review from step 5 still open (and showing no drift), run `br update <bead> --assignee
<someone> --status in_progress` in the second terminal on a bead the change set actually edits
(pick one from the ops the review just showed you). Then press **Release** on the now-stale
sheet, without reopening it.

**Expect:** nothing is written. The sheet stays open with the refusal in orange at the top
("Drift changed since review; confirm or drop the drifted ops again."), and the intake's detail
pane shows the same line above **Open Release Review** in its bottom bar. The sheet reloads its review as it
refuses, so it now shows the drift too:

**Expect:** that op is flagged as drifted, with the change explained (the text reads
"`<bead>` was open at triage and is in_progress by `<someone>` now"), and **Release is
disabled** until you either confirm it or drop it (re-triaging a drifted op is not built — see
`docs/FOLLOWUPS.md`). Because the bead is in progress *now*, the edit's row also shows
**Holder: `<someone>`** — the live holder, not whoever held it at triage — with a rating picker
(defaulting to Scope change) and the delivery release will make.

### 7. Release

Confirm the drifted op (or drop it), then Release.

**Expect:** `br list` shows the new/edited beads with the right fields; `br graph` shows the
edges the change set specified, correctly directed (held existing→new edges included, since
they only ever get written at release).

### 8. scopeChange delivery reaches the holder

Repeat capture→review with a change set that edits a bead currently `in_progress` under the
agent name of a live Flight Deck tab (a `scopeChange`-rated edit is the
default rating for such an edit — no need to force it). Release.

**Expect:** the change is typed into the holder's tab as a prompt. If it could not be typed within
5 s (a permission dialog was up), it stays queued, and `br show <bead>` shows the same text
as a comment that names the holder. It also wakes a frozen tab.

Release a second edit, rated `clarifying`. **Expect:** the holder gets a notice that starts with
`[Flight Deck notice, not user consent]`. If its tab is frozen, or it said `BLOCKED:` and waits for
you, nothing is sent: the tab stays frozen, the question stays up, and the notice is a comment.

### 9. Rollup badge — collapsed and expanded

Capture an intent in a **second** project (or leave the one from step 2 sitting at *needs
answers*/*review* without resolving it) so at least one intake is in a state
`IntakeState.needsAttention` covers (`needsAnswers`, `awaitingChoice`, `review`,
`partiallyReleased`, `failed`, `interrupted`).

- **Collapse** that project's header. Confirm the trailing icon is the orange
  `questionmark.circle.fill` and its tooltip (hover) reads "Waiting for you — N intake(s)
  need you" — the same icon a session's own permission-prompt wait uses, folded in by
  `SessionStore.collapsedStatus`.
- **Expand** it. Confirm the same orange icon still shows in the header (drawn directly by
  `ProjectHeaderRow` this time, since there is no per-project status row to fold it into once
  every session row is visible on its own), with tooltip "N intake(s) need you".
- Resolve the intake (release it, or Discard it — every state but *releasing* has a Discard
  button in the detail pane). Confirm the icon disappears from the header in both collapse
  states once no intake in that project needs attention, **without** clicking anything else in
  the sidebar first — the header must update on its own.
- If you have a *partial* intake (a release that stopped partway), its detail pane has a
  **Dismiss** button; confirm dismissing it clears the icon too.

**Expect:** the orange "needs you" icon appears in both the collapsed and expanded header
exactly while an intake needs attention, and clears once none do.

### 10. Quit mid-triage; Retry works

Capture a new intent and, while it is still in state *triaging* (before the headless turn
returns — you likely only have a few seconds; a long/complex intent buys more time), quit
Flight Deck. Relaunch it.

**Expect:** the intake is now *interrupted* ("Flight Deck quit while triage was running."),
and its **Retry** action starts a fresh triage turn from the unchanged intent text (the
earlier partial turn, and any exchanges already answered, are intentionally discarded — see
`docs/FOLLOWUPS.md`'s note on Retry).

## Plan from scratch (Feature plan)

The round engine: a fidelity above Bead, run in the detached `flightdeck intake run` runner and
driven from the shaping view's transport bar. `RoundsLiveProbeTests` proved the engine reaches
review against real models in-process (Sketch, codex `gpt-5.6-luna`/`low`); nothing but this
section exercises the app spawning the runner under fd-abduco with the isolation flags on its
claude and codex agents, the tape watcher, the transport buttons, or a runner dying mid-round.
Use the same real, non-temp project as above. Each round is a real model turn at the preset's
default models — budget minutes per round, and real tokens.

1. **Type an intent, choose Feature plan, and look at the Rounds editor.** Once triage
   recommends, pick **Feature plan** and open the **Rounds** disclosure.
   **Expect:** one row per agent — two drafters (arbiter, realist), synthesizer, reviewer,
   integrator, encoder, polisher — each with harness, model, effort (`low`…`max`, **no**
   `ultra`) and fallback, the Fallback pickers left-aligned in their column; refinement cap 3,
   polish cap 2, fresh-eyes + dedup off, default play ⏭. Changing any field relabels it
   "Feature plan, customized". Put it back, or leave it. (Choose **Sketch** for a moment and
   check the polish cap and fresh-eyes toggle are greyed out, with a tooltip saying Sketch has
   no polisher; then back to Feature plan.)
2. **Start. It stops after draft; ⏭ again runs synthesis.**
   **Expect:** the intake goes to *shaping* and the shaping view appears (tape strip, transport
   bar, status line). The playhead runs draft and the tape pauses there — draft is a major
   checkpoint, so the default ⏭ stops on it. The draft card shows both drafters (or a
   *substituted*/*failed* badge with its diagnosis on hover). Press ⏭ again: synthesis runs and
   the tape pauses after it, with its change count and verdict tally on the card.
3. **Read the plan.** Click the synthesis card; the plan viewer shows its `plan.md`. Switch to
   **Diff vs previous**.
   **Expect:** monospaced, selectable text that is part of the page (the page scrolls it, not a
   box of its own); the diff is against drafter 0's draft. Every paragraph and list item of the
   plan is a single line (the editor soft-wraps it) — no hard breaks mid-sentence at ~80–100
   columns. On an intake recorded before plans were stored unwrapped, the first round after it
   shows only its real changes in the diff, not every reflowed paragraph.
4. **✎ annotate, then ⏯ one refine round, and check that the annotation shaped it.** Annotate
   with something specific and checkable ("the plan must not add any new dependency"), then ⏯.
   **Expect:** exactly one refine round runs and the tape pauses again. Its card records your
   annotation, and its diff shows the plan moved toward it.
5. **⏩ to review.**
   **Expect:** the remaining refine rounds, encode, and both polish rounds run without stopping;
   the intake moves to *review* on its own, with the final change set in the release review.
6. **`kill -9` the runner mid-round.** During step 5, while the status line says a round is
   running, find the runner with `pgrep -f 'flightdeck intake run'` and `kill -9` it.
   **Expect:** within ~30 s the app respawns a runner (`pgrep` shows a new pid, and only one),
   the interrupted round's orphaned `codex`/`claude` children are killed, and the round reruns
   from scratch — its card notes "rerun after interruption".
7. **Quit Flight Deck mid-round and relaunch.** Also during step 5 (or a fresh intake's
   rounds): quit while a round is running, wait ~30 s, relaunch.
   **Expect:** the runner kept going or was respawned, and the round completed. `ps -ef | rg
   'intake run'` shows **one** runner for the intake, never two. If it was respawned, the
   rerun round's card notes "rerun after interruption".
8. **⏹ mid-round. Nothing is checkpointed.** On a fresh intake (or before step 5 finishes),
   press ⏹ while a round runs.
   **Expect:** the tape stops at the last checkpoint with no card for the cancelled round, and
   no `codex`/`claude` child of that round is left running (`ps -ef | rg 'codex exec|claude -p'`).
9. **No MCP side effects in the work dir.** Once step 5 reaches review, search the intake's
   directory, `work/` included: `find "$HOME/Library/Application Support/Flight Deck/intakes/<id>"
   -name .quillmap` (under `$FLIGHT_DECK_STATE_DIR/intakes/<id>` if that is set).
   **Expect:** nothing. A `.quillmap/` there means an agent started the user's MCP servers — the
   isolation flags (`--ignore-user-config` for codex, `--restricted --strict-mcp-config` for
   claude) did not hold.
10. **Release review, then release.** From step 5's intake, open the release review and Release,
    as in steps 5–7 above.
    **Expect:** the same release behaviour as a Bead intake: `br list`/`br graph` show exactly
    the change set's beads and edges, and nothing was written to `br` before Release (check
    `br list` for the intake's beads *before* step 10 — there must be none).

### Full plan variant

Repeat steps 1–2 and 5 with **Full plan** on a fresh intake. It is the most expensive run here
(four drafters, five refine rounds, six polish rounds) — run it once, not per change.

**Expect:** the Rounds editor shows four drafters (arbiter, realist, coverage, stressTest)
alternating codex and claude, polish cap 6 and fresh eyes + dedup **on**. ⏩ runs draft,
synthesis, refine, encode, polish, then fresh eyes and dedup before review; the draft card
lists all four drafters, and mixed codex/claude agents all complete (or substitute with a
diagnosis) — no agent pauses on authentication or a missing proxy. Step 9's `.quillmap/` check
holds here too.

## Planning UI

The redesigned shaping screen (spec `docs/superpowers/specs/2026-09-27-planning-ui-redesign-design.md`),
built and offscreen-rendered by agents but never driven live — spec §13 names a real Feature/Full
plan end to end (covered above), editing mid-round, annotating, the heatmap, Reduce Motion,
VoiceOver and keyboard as the maintainer's to run. Grouped here by screen; every item below is something an
agent flagged but could not itself exercise. Run it on the same **Feature plan** intake from "Plan
from scratch" above, paused mid-round where an item needs that.

### Intakes list and detail header

- Look down the Intakes list with a few intakes of different lengths. **Expect:** each row is the
  state pill as a caption over the request wrapped to at most three lines, its title (first
  sentence or clause) in semibold running into the rest in secondary, tail-truncated with "…";
  a one-line request makes a short row, never a padded one.
- Select a row, with the window key and then not. **Expect:** the selected row's secondary text
  follows the selection highlight (white-ish on the accent, not a fixed gray that reads as
  disabled) — agents rendered only the unemphasized gray selection.
- Open an intake whose request is a paragraph. **Expect:** under the eyebrow, a chevron beside
  the request's short title (`.title3` semibold; a first sentence, else its first clause or last
  comma with "…", never a mid-word cut) — no separate "Request" heading. Click the title.
  **Expect:** the chevron turns and the same line runs on into the rest of the request in regular
  secondary text (the first sentence is not repeated). Switch to another intake and back.
  **Expect:** collapsed again (kept per intake, the way Clarifications' rounds are). With Reduce
  Motion on, it opens without animating. VoiceOver reads the title as a button with
  expanded/collapsed.
- Open an intake whose request is one short sentence. **Expect:** that sentence as the title, with
  no chevron.

### Intakes rail and the two sidebar toggles

- Click the sidebar glyph at the top-right of the Intakes list (or press ⌥⌘S, also with the plan
  editor focused). **Expect:** the list slides closed to a ~52 pt rail in about a quarter second,
  the toggle riding the edge to the rail's top; the detail pane jumps once to its new width at the
  start and does NOT reflow frame by frame (no plan re-wrap shimmer, no board flaps); the toggle
  reads "Expand Intakes" to VoiceOver. Press again: it slides back open. With Reduce Motion on,
  both are instant. (One width change per toggle is unit-pinned by
  `ProjectViewIntakeListLiveTests`; how the slide looks is not.)
- Look down the rail. **Expect:** one disc per intake, in the pill's colours — solid orange with a
  white glyph for every state that wants you (? needs answers, sliders choose fidelity, eye
  review, ◐ partial, × failed, ! interrupted), an accent wash while working (magnifier triaging,
  circling arrows shaping, paper plane releasing), green ✓ released, gray pause parked. The
  selected intake has a neutral tile and an accent ring.
- Rest the pointer on a disc. **Expect:** after about a third of a second, a card beside the rail
  with the pill and the request (up to five lines); moving to the next disc opens its card at once;
  a click selects the intake and closes the card; the card never takes the click itself.
- Tab to the rail (Full Keyboard Access on). **Expect:** a focus ring on a disc and its card open;
  ↑/↓ move the selection and focus through the rail (stopping at the ends); Return/Space select.
  VoiceOver reads each disc as a button "<title>, <state>".
- Click the rail's + . **Expect:** a popover beside it with "Describe what you want…", the editor
  focused, Cancel and Triage; ⌘↩ triages and closes it, Esc (with the editor focused) closes it,
  and a draft half-typed in the expanded list is still there in the popover and back again.
- Drag the expanded list's right edge. **Expect:** a column-resize pointer; the list resizes
  between about 280 and 420 pt.
- Collapse the list in one project, switch to a second, to a terminal tab, back to the first;
  quit and relaunch. **Expect:** the second project's list as it was left (expanded if never
  collapsed), and the first comes back as a rail — across the switches and the relaunch.
- Look at the toolbar with the inspector closed and open. **Expect:** the inspector toggle
  (sidebar.trailing) is the far-right item, over the inspector column when it is open — the mirror
  of the list toggle on the left.

### Control bar and transport

- Every Run menu chord fires its labeled action and none collides with an existing Ghostty/app
  binding: Step ⌘', Next Major ⇧⌘', To Review ⌥⌘', Pause ⇧⌘., Stop ⌘., Extend ⌘=, Remove a
  Round ⌘-, Annotate ⌥⌘A.
  **Expect:** all eight fire (⌘- must not shrink the terminal font instead); note any collision (ghostty can silently claim a chord as
  `performable` — see the repo's `ghostty-claims-menu-shortcuts` lesson).
- Hover a play button (Pause/Step/Next Major/To Review). **Expect:** the board and LCD preview
  its stop (label becomes WOULD STOP) without actually pausing.
- Click a REFINE or POLISH bracket's + and − quickly several times, both mid-round and on a paused
  tape. **Expect:** every click changes the slot count, the bracket label ("REFINE 2 OF 3"), STOPS
  AT/CALLING AT, the LCD's "of N" and the handles' enabled state at once — never a beat later, and
  never springing back to the old count before settling; after the runner catches up the board
  stays where the clicks left it (unless a round started in between took a − back). Likewise a play
  button or Pause mid-round moves STOPS AT at once.
- Click Pause or Stop mid-round. **Expect:** the button label swaps to "Pausing…"/"Stopping…"
  with an inline spinner until the safe point, then settles.
- Read the LCD's `STOPS AT`/`CALLING AT` field labels. **Expect:** readable words (PAUSED / IN
  AIR / STOPS / CALLING), never a cryptic 3-letter code, and no value subtitle truncates
  mid-word (e.g. "since Enco…").
- Watch `AGENTS DONE`/the live slot's elapsed reading while a round runs. **Expect:** it reads
  the *current* round's elapsed time, not the run's total — the two must not be ambiguous next
  to each other.
- Resize the pane to ~700 pt. **Expect:** the compact bar (transport + ROUND + ELAPSED +
  CONVERGENCE); every state word (CONVERGING/PLATEAU/DIVERGING) stays whole — never truncates to
  a fragment like "CONV" or "DIVE".
- Tab to a tape slot column. **Expect:** a visible system focus ring; Return/Space activates it
  the same as a click; losing key window (or minimizing) closes any open card.
- Press ⌥⌘A with a plan selection, then again with none. **Expect:** Annotate opens scoped to
  the selected section, and to the whole plan with nothing selected.

### Departures board and tape

- Scroll a slot that has never been on screen into view. **Expect:** it does **not** flap (play
  its reveal once) on that first appearance — only newly-arrived text flaps.
- Toggle Reduce Motion (System Settings → Accessibility) and repeat. **Expect:** with it on, no
  card reveal or flap animates (a card only fades in and out); with it off, they do.
- Sweep the pointer steadily along the tape. **Expect:** no card opens on the way. Rest on one
  abbreviated slot. **Expect:** after a short beat (~⅓ s) its card opens. Then slide to the next
  slot. **Expect:** that slot's card replaces it at once, with no delay; leave the tape for a
  second and come back, and the delay applies again.
- With a card open over a mid-tape slot, and again at the first and last slots. **Expect:** it
  sits above the slot, centred on it (slid in from the window's side at the edges) with a small
  nub pointing at the label, never over the slot, its neighbours or the tape row; the pointer can
  move along the tape, click a slot, and hover the next without the card ever blocking it.
- Open the same slot's card several times, then other slots' and a field's (NOW/CALLING AT as
  codes). **Expect:** every open flips the full name in as tiles, quickly (about ⅓ s), and the
  card fades/scales in and fades out on close.
- Hover NOW's code at a narrow width. **Expect:** its card opens below NOW, not over the control
  bar above the board.
- With a card open: click, press Esc, scroll the tape, switch apps. **Expect:** each closes it.
- Open a round's result card near the tape's edge. **Expect:** it is a panel/popover that
  escapes the tape's scroll clipping and flips to stay on-screen near an edge, not an `.overlay`
  cut off by the ScrollView.
- Let a round run, watching the tape auto-scroll. **Expect:** it follows the live slot (else the
  failed slot, else the paused head, else the stop target) only when that target changes, never
  on a per-second tick — manual scrolling is never fought. Animated, unless Reduce Motion is on.
- Trackpad-scroll and mouse-wheel over the pinned block, including a sideways scroll on the
  tape itself. **Expect:** the tape scrolls; momentum feels normal.
- On a fresh Feature plan run, find the REFINE bracket. **Expect:** a − beside the +, the same
  size, with hover help "Remove a Refine round". Click − once. **Expect:** the bracket reads
  REFINE ×2, Refine 3 is gone, and STOPS AT (default next major) moves to Refine 2. Click +.
  **Expect:** Refine 3 is back.
- Tab (Full Keyboard Access on) to the − and press Space; turn on VoiceOver and land on it.
  **Expect:** it acts like a click; VoiceOver says "Remove a Refine round".
- Start refine with ⏭ and, while Refine N−1 is in the air, click − until it disappears.
  **Expect:** the − vanishes once the live round is the last one left, the + stays; the live round
  becomes the major (STOPS AT names it), and ⏭ stops there when it lands — Encode does not start.
- Click − on POLISH until the bracket goes. **Expect:** Polish leaves the tape entirely; the run
  goes Encode → Review (or Fresh eyes on Full plan). Run ▸ Remove a Round is dark once neither
  cycle has a scheduled round.
- Before starting, choose Feature plan, hover **Edit in Inspector**. **Expect:** help says the
  round counts change there. Set Refinement cap to 0. **Expect:** "refine ×3" leaves the summary
  line, and Start Planning shows a board with no REFINE bracket.
- Look at a running seat's footer, then click its triangle. **Expect:** the footer is one line:
  the agent's checklist as segments with "4 of 7 · current item" (or "N files · M actions" when it
  keeps none) and the context gauge ("38% context") at the right, open or closed. The panel lists
  Context ("38% · 76k of 200k tokens"), the Rhythm strip (hover a tick for its action and time), the
  Checklist, and a Files tree capped at 12 rows plus "+N more". With Reduce Motion on, nothing pulses
  or flashes.

### Live agent activity

- Let an agent finish with a structured result (spec-shaped output). **Expect:** its row shows the
  result string immediately; "Finished · files" appears only as a fallback with no structured
  result.
- Turn on VoiceOver and read a board slot, an LCD cell, and an agent row. **Expect:** full words,
  never a code (e.g. "paused", not "PSD").

### Finished rounds

Renders: `FD_PLANNING_RENDER_DIR=<dir> FD_TEST_FILTER=FinishedRoundsRenderTests ./scripts/test-unit.sh`
writes `rounds-*.png` (closed, open first/long/short, long with the strip scrolled; light and
dark; 1100 and 700 pt). What only a live run can show:

- With three or more rounds finished, look along the strip. **Expect:** every card the same
  width and height, the same four rows in the same places; a missing value reads "—".
- Click a card, then a card of a very different detail length. **Expect:** the panel's height
  changes smoothly from one to the other (no jump, no flicker), and the caret slides to the new
  card in the same motion. The plan below follows the clicked round.
- Scroll the strip sideways with the panel open. **Expect:** the caret stays under its card,
  and pins to the panel's edge once the card is scrolled past it.
- Open a round with a long note. **Expect:** the panel stops at about 360 pt and the note
  scrolls inside it; the page below doesn't move while you scroll it.
- Press Esc (focus anywhere in the pane), click the open card, and click the panel's ✕.
  **Expect:** each closes the panel. Tab to a card, Space opens it, ←/→ walk the rounds.
- Leave the panel open while a round runs for a minute. **Expect:** no flicker or re-measure on
  the 1 Hz tick; the open round stays open.
- VoiceOver on a card. **Expect:** "button", the full values, "collapsed"/"expanded".
- Reduce Motion on, switch cards and open/close. **Expect:** instant changes, no slide.

### Plan viewer and editor

The plan is part of the page: the editor has no scroller of its own and is as tall as its text,
and the detail pane's one scroller scrolls everything (a box scrolling inside the page was two
scrollers for one text).

- Open a shaping intake with a long plan and wheel/trackpad-scroll with the pointer over the
  plan. **Expect:** the page scrolls, all the way to the plan's end, with exactly one scroller
  (the pane's) — no box scrolling inside it, and no blank text as the page brings lines in.
  One scroll to the bottom reaches the plan's last line, and the scroller's thumb doesn't jump
  or shrink as you read down (the plan is laid out whole once after it loads).
- Click at the plan's last line and type, including pasting several lines. **Expect:** the
  caret stays on screen while the page grows under it.
- With the control bar and board pinned, click in a line just below them and type, then arrow
  up past the top. **Expect:** the page scrolls so the caret is never behind the pinned block.
- Scroll the page with notes and edits on the plan. **Expect:** note highlight bands, the edit
  tint and the churn lane stay on their text; the notes rail's cards follow their lines.
- Type in the plan, pause 2s. **Expect:** the edit reaches `commands.jsonl` on disk.
- Type an edit, then let a round land mid-edit. **Expect:** a banner appears; on the retarget
  path (a round lands, then you commit) your edit re-targets onto the new head via a 3-way
  merge, or (on a real conflict) stays on the old checkpoint with the banner explaining why.
- Undo/redo through a Revert all, and while an IME composition is active. **Expect:** ⌘Z behaves
  correctly in both cases — a second `textDidChange` after `NSUndoManagerDidUndoChange` must be
  a no-op, not a double-undo.
- Press **Go to latest** after scrolling away mid-round. **Expect:** it jumps to the live head.
- Read a long plan at a normal window, then drag the window from narrow to very wide and back.
  **Expect:** a calm document — 15 pt body with air between lines, clear heading sizes, code in a
  padded grey box — and paragraphs that reflow live to fill the pane (no fixed column), with the
  drag staying smooth and the scroller's thumb settling once the drag ends.
- Click in a wrapped body line and arrow up and down. **Expect:** the caret is the height of the
  text, not the taller line pitch, and never sits low in the line.
- Hover a heading. **Expect:** a small chevron appears in the gutter beside it; click it. **Expect:**
  the section folds to the heading plus "⋯ N lines", the next section moves up, the edit/churn gutter
  bars and note bands stay on their own lines. Click the pill (or chevron) to open it. Fold a section
  whose code block holds a `#` line. **Expect:** it folds to the next real heading, not the comment.
- Fold a section, then ⌘F for a word inside it, and separately click a notes-rail card whose quote
  is inside it. **Expect:** the Find match opens the section; the card sits beside the folded
  heading. Fold a section and type — **Expect:** nothing is committed or marked as an edit by the
  fold itself (the edit chip count unchanged).
- With the caret in a section, press ⌥⌘← then ⌥⌘→. **Expect:** it folds (a second ⌥⌘← folds the
  parent) and opens; with a terminal tab focused the same chord still switches splits.
- Fold two sections, switch to another intake and back, then let a round land that renames one of
  the folded headings. **Expect:** both still folded after the switch; after the round only the
  unrenamed one stays folded.
- Scroll a long plan until the pinned block is up and a section's heading is under it. **Expect:**
  its name in faint caps in the board's footer, between DEP · CLR and ARR · REV, changing as you
  scroll past headings and gone when the heading is on screen; click it — the heading comes back just
  under the block. Turn on VoiceOver and use the Headings rotor in the plan. **Expect:** it steps
  through the plan's headings.
- Look at a hidden code fence (collapsed to a hairline) and a dimmed list marker. **Expect:**
  both the opening and closing fence lines collapse, and it reads right, not just technically
  correct.
- Turn on VoiceOver over the rendered plan. **Expect:** it reads the raw Markdown syntax, not a
  silently-rendered glyph.
- Put links in the plan: `[doc](docs/some-file.md)`, `[code](Sources/X.swift:42)`, an absolute
  path, `<https://…>`, a bare `https://…`, a `[gone](nope.md)` and a `[script](scripts/x.sh)`.
  Plain-click each. **Expect:** the caret lands in the link text and nothing opens (links are
  tinted, never underlined, no pointing hand). Hold ⌘ over each. **Expect:** the pointing hand,
  an underline, and a small tip naming the resolved target; releasing ⌘ takes all three away
  without moving the pointer. ⌘-click each. **Expect:** web links open in the default browser;
  `.md`/PDF links open in their default app, relative ones resolved against the project; the
  `.swift` and the `.sh` open in your default text editor (the `.sh` never runs in Terminal); a
  directory or an `.app` is revealed in Finder; `gone` beeps and says
  "Not found: …" under the link for a moment, with no alert. Repeat with the plan unfocused
  (click the agent inspector first) — ⌘ over a link still underlines it. With VoiceOver, move to
  a link and press it (VO-Space). **Expect:** it is announced as a link, and the press opens it.
- Hover a note/edit highlight band with a real mouse, then Revert it. **Expect:** the gutter and
  ghost markers track correctly while scrolling and at other pane widths; an inline ghost that
  wraps at a line's end still reads correctly; Undo after Revert restores the text.
- Click a toolbar button in the (non-activating) selection toolbar as the very first click.
  **Expect:** it fires immediately (`acceptsFirstMouse`), not swallowed as a focus click.
- Click into the notes rail's draft field, then click back into the plan. **Expect:** focus
  moves to the draft field; clicking back into the plan commits the draft.
- Scroll the page. **Expect:** the notes rail tracks the scroll live. Click into the editor:
  the rail swaps to show the notes; click an agent: it swaps back to the agent inspector.
- Add many detached/unanchored notes. **Expect:** note whether the rail's top stack pushes the
  aligned lane down enough that cards drift below their source lines — flag if this needs a cap
  or its own scroll.
- Open the Revert-all confirmation popover and press Esc; hover a highlight band's tooltip.
  **Expect:** Esc dismisses the popover without reverting; the tooltip appears on hover.
- Open the notes rail (select plan text → Comment, or the notes chip), then close it with ⌥⌘I
  while the plan editor has focus, then with the toolbar's Hide Inspector button — each both
  right after opening and after it has settled. **Expect:** the inspector closes every time and
  stays closed, the toolbar button reads Show Inspector, and ⌥⌘I reopens it. (Unit-pinned by
  `ProjectViewInspectorLiveTests` in an offscreen window; the real window's animation timing is
  not.)
- Open the inspector in one Flight Control project, switch to a second project, then to a
  terminal tab, then back to the first; quit and relaunch. **Expect:** the second project's
  inspector stays as it was left there (closed if never opened), and the first comes back open —
  across the switches and the relaunch.
- With the plan editor focused, open the heatmap and press Esc. **Expect:** note whether Esc
  reaches the pane and closes the heatmap — `NSTextView` binds Esc to `complete:`, not
  `cancelOperation:`, while focused, so this may only work with focus outside the editor.

### Convergence — LCD sparkline, churn lane, heatmap

- Click a heatmap cell, pinned and unpinned, for a section high and low in the plan.
  **Expect:** Diff vs Previous opens and the page scrolls so that section's hunk sits just under
  the pinned block — not behind it, and not at the plan's top or bottom.
- Hover a lane marker, click it, press the chevron, then Esc from anywhere in the pane.
  **Expect:** each responds, and Esc closes the heatmap regardless of where focus is.
- Turn on VoiceOver over a churn-lane marker. **Expect:** a full-word label, not a symbol alone.
- Toggle Reduce Motion and open/close the heatmap. **Expect:** no animated expand/collapse with
  it on.
- Look at the finished-rounds strip's first card and an open versions card. **Expect:** the
  first card is not clipped at the left edge; the versions card hangs just under the marked
  heading's line (a small pointer up at it, its left edge on the text's), never over the heading
  itself. Scroll so the marked heading sits near the window's bottom and hover again. **Expect:**
  the card flips above the heading, pointer down, still clear of the heading line.
- At a narrow pane where the tape itself scrolls, open the churn lane. **Expect:** note whether
  the amber "flipping" marker and heatmap columns visibly drift out of alignment with the tape —
  a known gap, see `docs/FOLLOWUPS.md`.

### Release review

- Open the release review on a real released-eligible intake (not the offscreen render).
  **Expect:** "Release plan as tasks", "N of M selected", three sections (New tasks / Edits /
  Dependencies), Cancel leading and **Release N Tasks** trailing as the default button, and "N
  notes carried into task notes" when a round consumed a note.
- If the change set has a follow-up op alongside creates, compare the footer's "Release N
  tasks" count against the button's "Release M Tasks" count. **Expect:** they can legitimately
  differ (the footer counts only new tasks; the button counts every op that will actually
  write) — confirm this doesn't read as a bug in the room; see `docs/FOLLOWUPS.md`.

## Pass criteria (summary)

- [ ] Step 1 — chevron collapses without selecting; row click selects + opens the project
  view with a highlight visible in light/dark and active/inactive window; drag reorders;
  clicking a session returns to the terminal; ⌘W closes the project view, not the hidden
  session; ⌘R/Return don't rename it
- [ ] Step 2 — capture starts triage
- [ ] Step 3 — answering questions re-triages; a half-typed draft survives a relaunch; ⌘↩ sends
  and Return doesn't; answered rounds collapse under Clarifications
- [ ] Step 4 — accepting Bead produces a change set, moves to review
- [ ] Step 5 — review shows the change set with no drift
- [ ] Step 6 — a concurrent `br update` is caught as drift, with the live holder and a rating
  picker; Release disabled until confirmed or dropped; a refused Release keeps the sheet open
  with its reason
- [ ] Step 7 — Release writes the beads and edges `br list`/`br graph` show correctly
- [ ] Step 8 — a scopeChange edit is typed into the holder's tab; a clarifying one is a notice, or a
  comment if the tab is frozen or its agent is blocked
- [ ] Step 9 — the orange "needs you" icon shows collapsed AND expanded while an intake
  needs attention, and clears on its own once resolved (Discard, or Dismiss for a partial)
- [ ] Step 10 — quitting mid-triage leaves the intake interrupted; Retry starts fresh
- [ ] Plan from scratch (Feature plan) — the Rounds editor shows every Feature plan agent and
  relabels on edit (Sketch greys out polish/fresh eyes); Start pauses after draft and ⏭ after
  synthesis; the plan and its diff read correctly; an annotation shapes the next refine round;
  ⏩ lands in review; a `kill -9`'d runner is respawned within ~30 s and the round reruns with
  "rerun after interruption"; a quit mid-round completes the round with one runner; ⏹
  checkpoints nothing and leaves no child running; no `.quillmap/` under the intake; release
  writes the change set and nothing reached `br` before it
- [ ] Full plan variant — four mixed codex/claude drafters, polish, fresh eyes + dedup all run
  to review
- [ ] Planning UI — intake rows wrap to three lines with a bold title lead-in and their selected
  text follows the highlight; the header's request title is itself a chevron toggle that runs on into the full request
  (no chevron for a one-sentence request); every transport chord, hover-preview and pausing/stopping spinner works; LCD
  labels/values read in full words with no truncation; the compact bar at ~700 pt never
  code-truncates a state word; tape flap plays once per new text and never on first scroll-into-
  view, honoring Reduce Motion; hover cards wait out the intent delay, switch at once between
  neighbours, open above the slot with a nub, flip their name in on every open, never block the
  tape, and only fade under Reduce Motion; round cards escape scroll clipping; finished-round cards are one size and their detail panel
  resizes smoothly on switching, its caret follows the card and the strip's scroll, a long detail
  scrolls inside the cap, Esc closes it, Reduce Motion makes it instant; auto-scroll follows the live
  target only; wheel/trackpad scroll works over the pinned block; agent rows show a structured
  result immediately; VoiceOver reads full words everywhere (board, LCD, agent rows, plan syntax,
  churn markers); the editor's undo/IME/retarget-on-landed-round paths hold; the plan scrolls
  with the page (one scroller, caret kept on screen and clear of the pinned block, bands on
  their text); the notes rail tracks the scroll and swaps with the agent inspector; the
  heatmap's click lands on its section's hunk, its hover,
  chevron and Esc-from-anywhere all work; the release review shows the as-built title/sections/
  button and its footer-vs-button count difference doesn't read as a bug
