# Flight Control planning v2: Ask threads, visual blocks, pluggable visual providers

Status: approved 2026-10-31 (sections in conversation, full spec in Plannotator). Canvas interfaces in §8 agreed with the canvas session. Not yet implemented.
Supersedes nothing; extends the Level 2 "Author" pipeline ([intake design](2026-09-26-flywheel-intake-design.md) and its follow-ups) and the notes rail ([HANDOFF-plan-notes.md](../../HANDOFF-plan-notes.md)).
Depends on, for comps only: the canvas ([2026-10-24-visual-companion-canvas-design.md](2026-10-24-visual-companion-canvas-design.md), branch `feat/canvas-ts-engine`).

Words: UI and anything sent to an agent says *tasks* (never "beads"), *agent* (never "seat"), *Flight Control* (never "flywheel"). Code identifiers keep their names. `TerminologyGuardTests` and `AgentVocabularyGuardTests` apply to every new string.

## 1. Intent

The person planning wants to:

1. **Interrogate the plan.** Select a passage and ask why it is the way it is. Get an answer based on what the rounds actually did and on the repo. Push back, and have the outcome come back as diffs against the plan, without waiting for a full round.
2. **See it before it is built.** Judge a UI or an interaction from a mockup or an interactive comp, and an architecture from a diagram, and adjust them now. Today they find out that it doesn't feel right only after it's built.
3. **Annotate visuals** the same way they annotate text.
4. **Compare representations** of the same thing and choose the one that fits.
5. **Keep visuals inline**, as full-width blocks between paragraphs of the plan.
6. **Answer clarifying questions by choosing** (radio buttons, checkboxes, toggles, plus free text) instead of typing prose.
7. **Bring their own generators.** A team's design-system comp kit or diagram tool plugs in without patching Flight Deck.

**Success:** on a plan with a settings screen and a multi-component flow, the person can:
- open a thread on a sentence and get a cited answer in seconds;
- accept a diff with one click;
- see a comp of the screen inline, switch its states and pin a comment on a button;
- see the released tasks cite that comp as their fidelity reference.

### Decisions made in conversation

| # | Decision |
|---|---|
| D1 | A thread is anchored to a place: a quote, a section, a visual, or one element of a visual. "Ask" is a new button on the selection toolbar. |
| D2 | A **live thread agent** answers each thread, one headless turn per message. Round-level work stays with the existing note kinds. |
| D3 | An accepted diff is treated as a human edit. The person accepts or rejects it with ✓ / ✗. |
| D4 | There is one rail. Ask cards sit beside their quote, and opening one expands a wide **thread panel** with an index of every thread. |
| D5 | The thread agent sees **provenance** (the round history) and the **repo**, and can run read-only commands. It never re-runs planning. |
| D6 | The thread agent can make every annotation a person can (diffs, Comment, Highlight, Must change, Replace, Delete) and can ask structured questions. It loads the plan lazily. |
| D7 | Notes from the agent land as pending, labelled with their thread. Diffs from the agent wait for ✓. A per-thread **auto-accept** toggle applies diffs immediately. |
| D8 | The thread agent defaults to the intake's integrator agent and model, and can be changed per thread. It goes through the adapter layer, for all five adapters. |
| D9 | Direct edits to a comp are limited to text, state, variant and size. Layout and feel go through a pinned thread. Comps can be clickable flows across several screens. |
| D10 | Visuals are separate files, versioned with the plan and rendered inline. Planning and tasks reference them. |
| D11 | Visuals come from both rounds and threads. When the plan seems to need a visual, the clarifying questions offer it as a toggle with a cost estimate. A visual requested in a thread is made without asking. |
| D12 | Alternates show as the primary plus a filmstrip of thumbnails, with a two-up Compare mode. |
| D13 | Visual generators are **visual providers** under a Flight Deck contract. A provider-authoring skill ships with Flight Deck. |
| D14 | Release exports the plan and its primary visuals into the repo. Alternates go into a clearly marked `_unused-alternates/` subfolder. |
| D15 | The phone takes part: structured questions, threads, diffs, inline visuals and live comps. It has no pins on visuals in v2. |
| D16 | Rounds can propose changes to a visual but never replace its primary. Reviewers see each visual's source plus a rendered snapshot. |
| D17 | A diff shows as a **gutter bar**: the new text reads as normal prose with a thin green bar beside it. Hovering shows the old text struck through, and the buttons. |
| D18 | **The canvas backs comps.** `comp.*` kinds are canvas documents, and there is no separate HTML comp engine. |

## 2. Scope and build order

The work is in five phases, each usable on its own. There is one spec, one implementation plan per phase and one worktree branch per phase.

| Phase | Ships | Depends on |
|---|---|---|
| **P0** Structured questions | §4 | nothing |
| **P1** Ask threads | §5, §6, and the thread parts of §10 and §11 | P0 |
| **P2a** Visual blocks and diagrams | §7, §8 (Mermaid), the visuals parts of §11, §12 export, and phone visuals | P1 |
| **P2b** Canvas comps | §8 (canvas comps) | P2a, and `feat/canvas-ts-engine` merged to master |
| **P3** Pluggable providers | §9 | P2a (and P2b if comps are to be pluggable) |

**Out of scope for v2.** These go into `docs/FOLLOWUPS.md` when P1 lands:
- d2-language and image-model providers;
- pins on the phone;
- a live MCP front end for thread actions;
- re-running a planning stage from a thread;
- checking a built UI against its comp after implementation;
- moving a note forward onto text that replaced its quote.

## 3. Architecture

Architecture render: [architecture-v1.html](2026-10-31-planning-v2-renders/architecture-v1.html).

```
Flight Deck.app (Mac)                         Phone (FlightDeckMobile)
  PlanTextView                                  PlanReaderScreen
    VisualBlockView (WKWebView attachment)        inline visual (snapshot, tap → live)
  NotesRail: Ask cards · ThreadPanel + index    Thread screen · diffs ✓/✗
  StructuredQuestionView                        StructuredQuestionView
  VisualRenderHost (offscreen snapshots)        ── FleetKit wire (+ capability flags) ──
  IntakeService.send ─────┐                     FleetService · IntakePlanProjection
                          ▼
              intakes/<uuid>/commands.jsonl   (append-only; app, phone via Mac, ThreadRunner)
                 │                       │
                 ▼                       ▼
  IntakeRunner (rounds)            ThreadRunner (new, 1 per intake, fd-abduco)
   only writer of tape.json,        only writer of threads/ and visuals/
   checkpoints/                     ThreadWorkspace · ActionValidator · ProviderHost
                                    ProviderRegistry (repo › user › bundled)
  PlanExporter (at release) → repo docs/plans/<slug>/
```

**Single-writer rule (unchanged, and extended):**
- `IntakeRunner` stays the only writer of `tape.json` and `checkpoints/`.
- `ThreadRunner` is the only writer of `threads/` and `visuals/`.
- When a thread produces something that must reach the plan or a round (a note, or an accepted diff), it appends a command to `commands.jsonl`, the same way a human edit does.
- The app and the phone only append commands.

**ThreadRunner:**
- It is a detached process per intake, started through `FdAbducoRunnerSpawner` like `IntakeRunner`, so threads survive an app restart.
- It reads thread commands from `commands.jsonl`, runs turns, writes thread and visual state, and appends tape commands. It runs alongside rounds and never writes the tape.
- Turns queue per thread. Different threads run in parallel, up to the concurrency cap that rounds already use.
- It exits when the intake has no open threads and no queued visual jobs. The next thread command starts it again.

**On disk.** Everything is under `intakes/<uuid>/` and only added to, so old intakes load unchanged:

```
threads/<threadID>/thread.json      anchor, title, status, agent/model, autoAccept, session id, version followed
threads/<threadID>/turns.jsonl      one record per turn: your message, reply, actions, decision, errors
threads/<threadID>/diffs/<diffID>.json   proposed diff: target checkpoint, range, old, new, state
visuals/<visualID>/r<n>/            one immutable folder per revision (§7)
visuals/requests.jsonl              visual jobs from rounds and threads (written by ThreadRunner)
```

## 4. P0 Structured questions

**Model.** In `Sources/IntakeKit`. It adds structured fields beside the existing `[String]` questions in `TriageExchange`, without removing them:

```swift
public struct StructuredQuestion: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var kind: Kind            // single | multi | toggle | text
    public var options: [Option]     // empty for text; one for toggle
    public var recommended: [String] // option ids; empty means none
    public var allowOther: Bool      // always true for single and multi
    public var cost: Cost?           // set on visual-offer questions (§11)
    public struct Option: Codable, Equatable, Sendable { var id, label: String; var detail: String? }
}
public struct StructuredAnswer: Codable, Equatable, Sendable {
    public var questionID: String
    public var selected: [String]    // option ids
    public var other: String?        // the free-text field
}
```

- **Storage:** `TriageExchange` gains optional `structured: [StructuredQuestion]?` and `structuredAnswers: [StructuredAnswer]?`.
  - A legacy exchange (strings only) still decodes and still renders as text questions.
  - `qaTranscript` renders structured answers as `Q:` / `A: <labels>; Other: <text>`.
- **Schema:** the triage schema in `Triage.swift` gains the structured form. When a triage agent returns plain strings, they become `text` questions, so no adapter gets worse.
- **UI:** `StructuredQuestionView` on the Mac (SwiftUI), with a twin on the phone.
  - Radio rows for single, checkbox rows for multi, a switch for toggle, and a text field for text.
  - "Other…" expands into a text field.
  - The recommended option carries a "recommended" label and starts selected.
- **Wire:** `intake.answer(answers: [StructuredAnswer])`, behind the `structuredQuestions` capability flag.
- **Reuse:** the same component appears in threads (§6) and in the visual offer (§11).

## 5. P1 Ask threads: runtime

**One turn** is one headless run of the thread's agent, through the existing `HeadlessCommand` and adapter profiles. The run uses:
- `--resume <thread session id>` from the second turn on. Every planning adapter already supports resume and a schema-constrained final answer (`Sources/IntakeKit/Headless.swift`, `AgentProfile.swift`).
- The reviewer tool profile, plus **read-only Bash** (D5: planners can always interrogate the repo). The working directory is the project repo.
- From P2a on, **Write limited to the thread's current draft visual folder**, with nothing else writable. It is expressed as a path-scoped allow rule in each adapter's permission flags. An adapter that can't scope writes by path gets no Write, and its `makeVisual` actions are refused with that reason.
- The `ThreadActions` schema as the constrained final answer.
- Reply text streamed to the panel as it arrives.

**ThreadWorkspace.** It is rebuilt for every turn in `threads/<id>/workspace/`, from the checkpoint the thread follows:

| File | Contents |
|---|---|
| `outline.md` | Headings, with section ids and sizes |
| `sections/<id>.md` | One file per section of the current plan |
| `anchor.md` | The anchored quote and its section, or the visual and element |
| `provenance/<checkpoint>.md` | For each checkpoint: the drafts' positions on the anchored section, the cross-check issues and clusters that touch it, the integrator's change verdicts, and the notes the checkpoint consumed. Each item has a stable citation id. |
| `intake.md` | The request and the triage Q&A |
| `visuals.md` | The visuals catalogue and the kinds available (from P2a on) |

The repo itself is referenced by path.

The first turn's prompt holds only the outline, the anchor, the anchor's section, and an index of the other files. The agent reads the rest with its ordinary read tools when it needs them (D6).

**ThreadActions schema.** This is the final answer of each turn:

```json
{
  "reply": "markdown, with citations as [cite:<id>]",
  "decision": "0-3 lines; what was decided this turn, or empty",
  "actions": [
    {"op": "proposeDiff", "checkpoint": 12, "quote": "...", "prefix": "...", "suffix": "...", "replacement": "..."},
    {"op": "addNote", "kind": "mustChange", "anchor": {...}, "note": "..."},
    {"op": "askQuestion", "question": {StructuredQuestion}},
    {"op": "makeVisual", "kind": "diagram.sequence", "brief": "...", "anchorSection": "s3"},
    {"op": "addAlternate", "visualID": "...", "kind": "...", "brief": "...", "reason": "..."}
  ]
}
```

Diffs are anchored with the existing `NoteAnchor` scheme (quote, prefix, suffix, section), so a diff is located the same way a note is.

**ActionValidator** checks each action against the checkpoint it targets:
- a diff's quote must be found exactly once;
- kinds and anchors must be valid;
- question ids must be unique.

A failure is fed into the next turn as an error block. After **2** failed retries the card shows "couldn't apply" and the reason. A citation that doesn't match a workspace id is shown as plain text, never as a link.

**Commands.** These are new `TapeCommand` cases where they touch the tape. `ThreadRunner` reads the thread-only commands:

| Command | Writer | Effect |
|---|---|---|
| `thread.open(threadID, anchor, agent, model)` | app, phone | ThreadRunner creates the thread |
| `thread.message(threadID, text)` | app, phone | Queues a turn |
| `thread.answer(threadID, [StructuredAnswer])` | app, phone | Queues a turn with the answers |
| `thread.setAutoAccept(threadID, Bool)`, `thread.setAgent(...)`, `thread.resolve(threadID)` | app, phone | Changes thread state |
| `applyThreadDiff(threadID, diffID, text?)` | app, phone (on ✓, with optional edited text) | IntakeRunner applies it as a human edit (the `plan.user.md` layer) and records the thread as its source |
| `note(PlanNote)` with `source: thread(threadID)` | ThreadRunner | Same as today; the new optional field labels the card |

`applyThreadDiff` uses the same path as `editPlan`, including `PlanEditRouter` / `EditLayer.retarget` when a newer round has landed. An old runner drops the unknown command, as it already does with unknown commands. The Mac never offers threads to a runner that predates them: the runner advertises a `threads` capability in `tape.json`.

**Following versions:**
- A thread follows the newest checkpoint. When a round lands, the next turn's workspace is rebuilt, and the conversation shows a divider ("Now reading Refine 3").
- A pending diff keeps the checkpoint it was proposed on and is rebased with `EditLayer.retarget`.
- If the rebase fails, the diff becomes **stale**. It is never applied as a guess, and it offers a **Re-propose** action that runs one turn against the current version.
- With auto-accept on, diffs always target the newest checkpoint.

**Resolve.** A resolved thread moves to Resolved in the index. It takes no more turns until it is reopened, and it never feeds rounds. Notes it left are separate and still feed the next round.

## 6. P1 Ask threads: UX

Renders: [thread-ux-v1.html](2026-10-31-planning-v2-renders/thread-ux-v1.html) (layout) and [diff-slim-v2.html](2026-10-31-planning-v2-renders/diff-slim-v2.html) (option B, the one chosen).

**✦ Ask** is the last button on `SelectionToolbar`.
- With a selection, it opens the panel on a new thread anchored to that selection, with the composer focused.
- With no selection, it starts a thread on the whole plan.
- The *Question* note kind is removed from the toolbar (§13).

**Ask cards** sit in the notes rail's aligned lane beside their quote, the same way notes do.
- Each card shows a title, live status ("answering"), a one-line excerpt of the latest reply, counts (diffs, notes, messages) and Open ⤢.
- A stale thread shows a stale pill and Re-propose.
- Notes the agent made show "✦ from thread …" and can be withdrawn, as notes can today.

**Thread panel.** "Threads (n) ⤢" in the rail header, or opening a card, replaces the rail with a wide panel.
- **Index**, on the left:
  - a filter field;
  - three groups: **Open** (by section, in plan order), **Needs you** (the agent asked a question, or a diff is waiting) and **Resolved**;
  - "＋ New thread on whole plan".

  Selecting a thread scrolls the plan to its anchor.
- **Conversation**, on the right:
  - The header has the title, Resolve, the agent/model menu, the auto-accept switch, the version the thread follows, and the anchored quote.
  - Citations are chips. They open the intake, a checkpoint (through the round list navigation), a cross-check issue, or a `file:line`.
  - Structured questions appear inline (§4).
  - Actions are listed, each linked to its copy in the plan.
  - The composer sends with ⌘↩, and sends and resolves with ⌘⇧↩. While the panel has focus, ⌘[ and ⌘] move between threads.

**Diffs in the plan (D17, option B):**
- At rest, the proposed text reads as normal prose, with a 3 pt green bar in the left margin and a small ✦.
- On hover, the old text appears struck through above it, with a compact toolbar: ✓ Accept, ✗, Edit, and ✦ (open the thread).
- Edit lets the person change the new text in place before accepting.
- There is no header bar, and every diff uses this form whatever its size.

The panel's state (which thread is open, panel width) is remembered per intake for the session, like `otherVersionsExpanded`.

## 7. P2a Visual blocks: format and storage

**In the plan.** A visual is a fenced block. It is plain text, so the plan stays readable anywhere:

````
```fd-visual id=pairing-handshake
Pairing handshake: phone, Mac and hostd
```
````

The body line is the caption. An integrator can write `id=… pending` as a placeholder for a visual it has requested (§11). The block renders full width in the plan (D10).

**Revisions.** Each revision lives in `visuals/<visualID>/r<n>/`, which never changes once final:

```
manifest.json     provider id+version, kind, title, entry, states, sizes, pins scheme,
                  checkpoint made on, made by (thread|round|you), parent revision,
                  alternates [{revision, kind, reason, by}], primary: true|false
<source files>    e.g. diagram.mmd, or canvas.ref.json (P2b)
snapshot@<state>-<size>.png
pins.json         pins on this revision
```

**Block state.** `visuals/<visualID>/block.json`, written by ThreadRunner, lists the visual's representations in filmstrip order and marks the ★ primary. Every plan checkpoint records the block states it saw, so an old version of the plan shows its visuals as they were then.

**Pins.** A pin is a note anchored to an element: `{revision, target, note}`.
- The `target` is, in order of preference: a node id (diagrams), a canvas element id (comps), or an `{x, y}` position as fractions of the block (the fallback).
- Pins are `PlanNote`s with a new optional `visualAnchor`, so they go to rounds like any other note.
- If a pin's target is gone in a later revision, the pin is listed under the block's "on another revision" section, the same way notes are pinned to versions. It is never moved to a guessed target.

## 8. P2a/P2b Visual blocks: rendering, comps and editing

Renders: [visual-block-alternates-v2.html](2026-10-31-planning-v2-renders/visual-block-alternates-v2.html) (option B with Compare, the one chosen) and [visual-blocks-v1.html](2026-10-31-planning-v2-renders/visual-blocks-v1.html).

**VisualBlockView (Mac)** is an attachment in `PlanTextView`. It holds a header and a `WKWebView`:
- **Header:** the title, a chip with the primary's kind, **states** and **sizes** segmented controls (from the manifest), Pins (n), Compare, ✎ Edit (comps only) and ✦ Ask.
- **Body:** the live render.
- **Filmstrip:**
  - a thumbnail of every representation, with ★ on the primary;
  - an amber outline and its reason on an alternate that a round proposed;
  - "＋ Another view…", which opens the block's thread with a `makeVisual` request already filled in.
- **Compare** splits the body two-up, with "Make primary" on the right pane, then collapses back.
- **Off-screen blocks** show their snapshot and switch to the live view when scrolled into view, so a plan with many visuals never runs many web views.
- **Loading:** the web view loads only from the revision folder (`loadFileURL(_:allowingReadAccessTo:)` scoped to it). Networking is disabled, and navigation outside the folder is cancelled.

**Diagrams (P2a)** come from the bundled provider `fd.diagram.mermaid`:
- sequence, component (flowchart), flow, state and ER diagrams;
- rendered with a pinned, vendored `mermaid.js`;
- pins use node ids.

`fd.diagram.svg` (P3) is the hand-written fallback.

**Comps (P2b, D18).** `comp.screen` and `comp.flow` are **canvas documents**.
- **Source.** A comp revision's source is `canvas.ref.json`: the canvas document id, the document checkpoint id, viewport presets and states. The canvas journal and blobs stay in canvas storage, which the canvas service owns.
- **Generation.** The agent writes canvas NDJSON operations to the draft revision folder. `ProviderHost` streams them to the canvas engine (`flightdeck canvas stream`) and records the resulting checkpoint id. Generation is incremental and resumable, as the canvas spec defines.
- **States and sizes.** States are canvas screens or variants declared in the document. Sizes are canvas viewport presets. A clickable flow is a canvas document with several screens, and its filmstrip slot shows a storyboard strip.
- **Pins** are canvas annotations (element id plus revision). They are mirrored into `pins.json`, so rounds and export can read them without the canvas engine.
- **Edit mode** is the canvas's own editing, restricted to replacing text and switching state and size (D9). Saving creates a canvas checkpoint and a new comp revision. The edit reaches later turns and rounds as a human edit, so no agent regenerates over it.
- **Comments.** For a comp attached to an intake, the canvas's "send comments" delivery goes to that comp's thread as a `thread.message` command, not to a terminal session.
- **Rollout.** The canvas spec's rollout flag controls this. Comps appear only when the canvas is enabled. Mermaid diagrams work without it.

**How this maps onto the canvas plan's Task 10.** Task 10 is owned by the Visual Companion 2 session. That session has confirmed the shapes below against `feat/canvas-ts-engine`, and it treats them as proposed until you approve this spec.
- **`CanvasArtifact`** is the native model of `canvas.ref.json`: `{canvasID, documentID, branchID, checkpointID, screens: [id], viewports: [id], createdBy: thread|round|you, intakeID, visualID, revision}`. It is a durable reference, never a URL.
  - There is one document per canvas, rooted at scope `"root"`, and `{canvasID, documentID}` is the durable identity.
  - `branchID` is needed because a restore followed by an edit continues on a new branch.
  - **States are the comp's screen-scope node ids.** A multi-screen flow is several screen nodes. **Sizes are kit viewport profiles.** Task 10 declares both lists in the document root props, and `checkpoint.inspect` returns them.
- **`CanvasProvider`** is the native side of the bundled `fd.comp.canvas` provider (§9). `ProviderHost` calls it through the app's local control socket (`flightdeck canvas …`), because the canvas engine lives in the app's WKWebView.
  - **Create:** `flightdeck canvas create --intake <uuid> --visual <id>`. This is a canvas owned by the intake: its authority comes from the intake, not from a tab, because a detached ThreadRunner has no tab. Task 10 adds it.
  - **Stream:** `canvas stream` takes NDJSON, with a durable acknowledgement per line. `engine_not_ready` is retried with the original eventId. This exists today.
  - **Checkpoint:** `checkpoint.create` takes a checkpointId the caller chooses, which is **`<visualID>-r<n>`**. It is idempotent on the eventId. This exists today.
  - **Export one checkpoint:** `canvas export-checkpoint <canvasID> <checkpointID> --out <dir>` writes static HTML plus the pinned kit CSS and fonts, with no engine and no scripts. Release export and the phone bundle both use it. Task 10 adds it.
  - **Pins:** `annotation.list` is the source for the `pins.json` mirror. This exists today.
  - If the app isn't running, the visual job fails with "open Flight Deck to make comps". It never waits silently.
- **`CanvasAttachmentView`** is the body of `VisualBlockView` for a comp revision. Task 10 adds it, with:
  - a **read-only mount at an exact checkpointID** that never moves a branch head;
  - the restricted edit mode (text plus screen/viewport switching), where saving creates the next `<visualID>-r<n>` checkpoint;
  - annotation mode for pins.

  Element ids survive text edits, and annotations attach to node ids. Confirmed.
- **Annotations** on an intake comp use a new canvas outbox destination type, `intakeThread`. Swift appends `thread.message(threadID, text, elementId, subjectRevision)` to `intakes/<uuid>/commands.jsonl` together with the outbox receipt.
- **Snapshots of comps** come from the canvas: in Task 10, `WKWebView.takeSnapshot` on the offscreen engine view, one PNG per screen and per viewport. VisualRenderHost asks the canvas for comps instead of rendering them itself. This is unmeasured: the offscreen view suspends rAF, so layout has to be confirmed final before each capture.
- **Phone:** the live engine is macOS only. The phone never shows a snapshot (wave 2): a comp runs its exported page live, inline and full screen, in the phone's locked-down web view (Errata: wave 2 phone).

Spike questions (1), (3) and part of (2) below are already answered. P2b's spike now confirms (2), the read-only mount, and (4), iOS, on the merged branch.

**Integration spike (the first task of P2b).** On the merged canvas, confirm that:
1. a document can be created and streamed headlessly from `ProviderHost`;
2. a document checkpoint can be rendered read-only at a given checkpoint id inside `VisualBlockView`;
3. element ids stay the same across the text-only edits allowed here;
4. a static export of one checkpoint renders offline on iOS.

If (4) fails, the phone says the comp opens on the Mac until it is fixed; it never shows a snapshot instead (Errata: wave 2 phone).

**VisualRenderHost** lives in the app, because WebKit needs it.
- When a revision becomes final, it renders `snapshot@<state>-<size>.png` offscreen: every declared state at the default size, plus the default state at every size.
- Snapshots exist only while the app is running. A round that runs while the app is closed gets source only, and its record says so.
- Running WebKit inside the detached runner was considered and rejected, because it would add a new kind of fragility.

## 9. P3 Visual providers

A **provider** is a folder with a `provider.toml`, which is TOML like `delegate.toml` and `[infra.*]`:

```toml
id = "fd.diagram.mermaid"
name = "Mermaid diagrams"
version = "1.0.0"
contract = 1

[[kind]]
id = "diagram.sequence"
summary = "Message order between named participants"
output = "mermaid"          # html | svg | png | mermaid | canvas
entry = "diagram.mmd"
pins = "nodes"              # nodes | canvas | dom | xy
states = []
sizes = ["default"]
cost = { seconds = 20, tokens = 6000 }
instructions = "kinds/diagram.sequence.md"
assets = []

[generator]                 # optional; omit for a data-only provider
command = ["./bin/render", "{source}", "{out}"]
timeout = "60s"
network = false
```

**Making a visual** (`makeVisual`, from a thread or from a round's request):
1. The agent chooses a kind from the catalogue in its workspace. The catalogue lists every enabled provider's kinds with their summaries, and lists unavailable kinds with the reason.
2. ThreadRunner creates a draft revision folder, copies in the kind's `assets`, and gives the agent the kind's `instructions` and the folder path.
3. In the same turn, the agent writes the source and a small `visual.json` (title, caption, states) with its scoped Write (§5). It's only files and instructions, so it works on all five adapters.
4. If the provider declares a `[generator]`, `ProviderHost` runs it inside ThreadRunner, never inside the agent:
   - the working directory is the draft folder;
   - it has a timeout and no network;
   - it runs under `sandbox-exec` where available;
   - its output must stay inside the folder.

   With `output = "canvas"`, the built-in canvas streamer (§8) is used instead.
5. **Validation:** the entry file exists, the declared states exist, there are no external URLs, and the folder is at most 10 MB. Then `manifest.json` is written, the revision is final, and VisualRenderHost renders its snapshots.
6. A validation failure goes back to the agent in its next turn, with up to 2 retries. After that, the block shows "couldn't make this visual" and the reason.

**Where providers come from, in order of precedence:**
1. the repo, `.flightdeck/visual-providers/`;
2. the user, `~/Library/Application Support/Flight Deck/visual-providers/`;
3. bundled with Flight Deck.

A repo provider with the same `id` overrides the others in that repo. Settings → Planning lists providers with their source and an on/off switch.

**Repo trust gate:**
- A repo provider with no `[generator]` is data only and is used without asking.
- A repo provider with a generator needs a one-time approval. The approval is recorded against a SHA-256 of the provider folder, so any change to the folder asks again.
- Until it is approved, its kinds are listed to the agent as unavailable, with the reason.

**Contract versioning.** Providers declare `contract = 1`. A provider with a higher contract number shows "needs a newer Flight Deck" and is never partly loaded. Within one contract version, fields can only be added.

**Bundled set:**
- `fd.diagram.mermaid`, rewritten as a contract-1 folder in P3, which tests the contract on a real provider;
- `fd.diagram.svg`;
- `fd.comp.canvas` (`output = "canvas"`), once P2b has landed.

**Provider-authoring skill.** `flight-deck:visual-provider` ships in the bundled plugin. It reaches claude through `--plugin-dir` and codex through the `CODEX_HOME` skill path, following the existing patterns in `ClaudePluginLocation` and `CodexDelegateSkill`.
- It writes a provider folder in one of two ways:
  - from a description;
  - by wrapping an existing skill, where the skill's body becomes a kind's `instructions` and its assets become `assets`.
- It then runs **`flightdeck provider check <dir>`**. That validates the manifest and its kinds, then makes one sample visual per kind with a cheap model, validated exactly as `ProviderHost` would validate it.
- A provider that passes `check` loads in planning.

## 10. Phone and wire

**Capability flags** in the Mac's intake detail: `structuredQuestions` (P0), `threads` (P1), `visuals` (P2a), `comps` (P2b).
- The phone shows a feature only when its flag is present, so an old Mac never receives an op that would make it drop the socket.
- New projection fields are optional, so an old phone ignores them.

**Ops.** Each new case lands in one commit with every handler arm, because wire enum cases are atomic.

| Op | Purpose |
|---|---|
| `intake.answer(answers)` | §4 |
| `intake.thread.send(threadID?, anchor?, text)` | Reply to a thread, or open one when `threadID` is nil. The anchor is the reader's block index plus a quote, as for phone notes. |
| `intake.thread.get(threadID, since?)` | Fetch messages on demand; they are never pushed |
| `intake.thread.resolve(threadID)` | Resolve a thread |
| `intake.diff.decide(threadID, diffID, accept)` | Accept or reject a diff; refused with `diff_stale` when the diff is stale |
| `visual.fetch(visualID, revision, part: snapshot\|bundle)` | Sent in chunks. A revision never changes, so it is cached by `(visualID, revision)` indefinitely. At most 10 MB. |

**Projection** (`IntakePlanProjection`) carries:
- thread summaries: title, anchor, status (open, needsYou, stale, resolved), counts, and the latest excerpt;
- pending diffs in full;
- open questions;
- visual references (id, revision, kinds, alternates, states), so the reader can lay out blocks before their bytes arrive.

**Phone UI.** Files stay flat in `Sources/FlightDeckMobile/`.
- **Plan reader:** a visual shows inline live, in a pooled, locked-down `WKWebView` (at most four mounted), with its state and size switches and a filmstrip of its representations; until its view and bytes are ready it is a placeholder with the title and a spinner, never a snapshot. Tapping opens a full-screen live `WKWebView` from the cached files, with networking off and state and size switches; a diagram pinches and pans. No pins in v2.
- **Diffs:** the same gutter-bar form. Tapping shows the old text, with Accept / ✗.
- **Ask:** added to the reader's selection menu beside Note. It opens a thread screen with the conversation, inline structured questions and a composer.
- **`StructuredQuestionView`:** shared by triage and threads.
- **Needs you:** the intake's row in the fleet list shows a count badge, reusing the unread mechanism.
- **Sending:** sends go through an outbox like `NoteOutbox` and show as pending until the projection agrees.

## 11. Rounds integration

**What rounds see** (additions to `RoundPrompts.steering`):
- **Thread decisions since the last round.** For each thread touched, its title, its anchor and its latest `decision` line. Accepted diffs already arrive as human edits. The decision line carries the reason behind them, so a refine round doesn't quietly undo them.
- **Visuals.** For each block: id, kind, anchor section, the primary's source path, the default snapshot path, and its pins.
  - Agents read snapshots with their image-capable read tool.
  - An adapter that can't read images in headless mode gets source only, and the round record says so.
  - A new `image.read` cell in `test-adapters.sh` establishes which adapters can. Claude's Read opens PNGs; the other four are unverified.

**What rounds may do** (schema additions):
- The integrator can add a ` ```fd-visual id=… pending``` ` placeholder together with a `visualRequest {id, kind, brief, reason}`.
- The integrator can propose an alternate: `{visualID, kind, brief, reason}`.
- Reviewers can aim an issue at a visual: `{visualID, pin target, issue}`. Cross-check clusters treat it like any other issue.

**What rounds may not do:** change a primary, delete a block, or edit a revision (D16).

**Visual requests from rounds** are recorded in the round's checkpoint record. ThreadRunner picks them up:
- If the kind was approved in triage, or has already been approved for this intake, it is generated at once, and the placeholder shows "Generating…".
- Otherwise it shows as a **suggested visual** chip, with its cost and a "Make it" button. Nothing is spent until the person clicks it.
- Proposed alternates land in the filmstrip with the amber outline.

**Triage visual offer (D11).** When triage judges that a plan calls for visuals, it returns a `multi` structured question that lists candidate visuals plus "Other…".
- Each option carries a `cost`: approximate seconds and tokens from the provider manifest, scaled by the chosen model's price.
- The kinds the person checks are approved for the intake in advance.

## 12. Encode and release export

**Encode.** The encode prompt receives the visuals catalogue. For each task, it cites the visuals that task implements, by id and state. Each task body gains:

```
Fidelity references (implement to match; don't redesign):
- docs/plans/<slug>/visuals/<id>/ — states: default, empty, error
```

Citing an id that doesn't exist fails encode validation, as a broken dependency edge does.

**PlanExporter** runs during release, before `br create`, so every cited path already exists. It writes:
- **`docs/plans/<slug>/plan.md`.** Each `fd-visual` block becomes an image link to its default snapshot, plus a link to its folder.
- **`visuals/<id>/`.** The primary's files, its snapshots, `pins.json`, and a `README.md` giving the kind, the states and how to open it. A canvas comp is exported through the canvas's export path, as an offline bundle of its checkpoint.
- **`visuals/<id>/_unused-alternates/<n>/`.** Each has a one-line `README.md`: "Not chosen. Do not implement from these."

Rules for the export:
- **Slug:** taken from the intake title, made unique with `-2` and so on. Releasing the same intake again overwrites its own folder, and git keeps the history.
- **Commit:** **it commits those paths only**, with a message in the house style (`docs: plan <slug> for release`). It never touches other changes in the shared working copy.
- **Confirmation:** the release confirmation sheet lists the files and the commit.
- **Safety:** uncommitted changes under `docs/plans/<slug>/` block the release with a message, and nothing is overwritten.

## 13. Migration and compatibility

- **Storage is only added to:** new optional fields, new files, new commands. Old `tape.json`, `commands.jsonl`, `intake.json` and checkpoint folders load unchanged, and an old runner drops unknown command lines.
- **The *Question* note kind** is removed from the toolbar and from the phone composer.
  - Existing Question notes stay readable and still feed rounds.
  - An old phone that sends `question` is still accepted.
  - No data is rewritten.
- **New optional fields:** `PlanNote` gains `source` (thread) and `visualAnchor`; `TriageExchange` gains the structured fields; `WireNote` and the intake detail gain optional fields.

## 14. Testing

**Rules:**
- TDD: each test is seen failing against the code it targets before the fix.
- No assertion is weakened.
- **Nothing that opens a window, launches the app or runs XCUITest runs on the development Mac.**

| Layer | How |
|---|---|
| Pure logic | Unit tests via `./scripts/test-unit.sh`, which runs on the UI-test Mac. See the list below. |
| Runner end to end | `ThreadRunner` against a scripted fake agent, following `scripts/opencodeprobe/fake_llm.py`. Cases: one turn, a retry after a bad diff, two threads in parallel, a round landing mid-turn, and a visual job with a generator. No tokens spent. |
| Live adapters | New `thread.turn`, `image.read` and `write.scoped` cells in `./scripts/test-adapters.sh`, cheap tier by default. |
| Wire | `IntakeWireCodingTests` round trips for every op and projection field, and decoding between old and new Mac and phone builds in both directions. |
| Rendering | Offscreen `layer.render(in:)` renders of Ask cards, the panel, the diff bar and the visual header, inspected as PNGs. WebKit snapshot tests in the hosted unit suite on the UI-test Mac. |
| Phone | `./scripts/test-ios.sh`: `StructuredQuestionView` logic, the thread outbox and the visual cache. |
| UI flows | Only through `FD_UITEST_ONLY=… ./scripts/smoke-remote.sh`. P1: Ask → reply → accept diff. P2: open a visual → switch state → pin. |
| Maintainer GUI checklist | A new `docs/FLIGHT-CONTROL-PLANNING-V2-CHECKLIST.md`, with one section per phase. Every GUI claim in a phase report has an entry. |

The pure-logic unit tests cover:
- decoding structured questions, including legacy `[String]` questions;
- parsing `ThreadActions` for each adapter, from fixtures **captured from real CLI output**;
- `ActionValidator`: a diff applies, a diff is stale, and a rebase through `EditLayer.retarget`;
- `ThreadWorkspace`: splitting the outline and sections, and building a provenance index from a scrubbed real checkpoint folder;
- the order in which pins are resolved;
- manifest parsing and the trust hash;
- `PlanExporter`'s paths and the scope of its commit;
- loading old files;
- an old runner tolerating the new commands.

## 15. Docs updated in each phase's branch

- `docs/ARCHITECTURE.md`: threads and visuals sections, and the single-writer table.
- `docs/HANDOFF-plan-notes.md`: Ask cards beside notes, and the Question kind retired.
- A new `docs/HANDOFF-planning-v2.md`.
- `docs/FOLLOWUPS.md`: the out-of-scope list from §2.
- The GUI checklist from §14.

## 16. Risks and open verifications

1. **Image reading per adapter** is unverified for codex, grok, gemini and opencode in headless mode (§11). Mitigation: a capability cell, and source only as the fallback.
2. **Canvas readiness gates P2b.** Mitigation: P2a ships diagrams independently, and the P2b spike (§8) answers the four integration questions before any comp UI is built. The canvas is being built in parallel by the Visual Companion 2 session.
3. **Snapshots need the app running** (§8). Accepted; the round record notes it.
4. **Thread agents' tools are wider than reviewers' tools.** They get read-only Bash, under the same restricted-command policy reviewers already run with, plus Write limited to the current draft visual folder (§5). The `write.scoped` cell checks that each adapter enforces the path limit. An adapter that can't enforce it cannot make visuals from threads.
5. **Comps need the app running**, as snapshots do, because the canvas engine runs inside the app (§8). Accepted; a comp job fails visibly when the app is closed.
6. **Live threads cost tokens.** Each message is a resumed headless turn. The thread header shows the agent and model. The default is the integrator's, and the person can choose a cheaper one per thread.

## 17. Errata from P1 (what was built where the spec differs)

These bind over the sections above. R1–R9 are the P1 plan's rulings
([plan](../plans/2026-10-31-planning-v2-p1-ask-threads.md)); the rest are rulings made during the
build.

- **R1, read-only Bash (§5).** Only codex and gemini can confine a shell to reading. Claude gets a
  read-command allow-list (`rg`, `git log/show/diff/blame/grep`, `ls`, `cat`, `head`, `wc`,
  `find`); codex and gemini keep their sandboxes; grok gets Read/Grep/Glob only. **OpenCode thread
  agents get no bash at all** (`permission.bash {"*":"deny"}`; path-argument filtering proved
  unreliable) and read/grep/glob/list only. Grok and OpenCode threads say "reads files only".
  Claude, codex and gemini threads keep round-seat parity for reads outside the repo.
  *Errata (wave 2, stream C):* superseded. Every headless planning agent now runs inside
  `AgentSandbox`, so grok (`run_terminal_cmd`) and OpenCode (`bash: allow`) threads have a shell,
  no thread says "reads files only", and no agent reads outside the repo and its workspace. See
  "Errata: wave 2 confine".
- **R2, streaming (§5).** The reply lands when the turn ends; during the turn the card and panel
  show live activity ("reading §3", "running rg …", "thinking").
- **R3, concurrency.** ThreadRunner's own cap: 2 concurrent turns per intake.
- **R4, rebase.** `PlanRebase.retarget` (IntakeKit) replaces `EditLayer.retarget` for the runner.
- **R5, liveness.** ThreadRunner has its own `threads/runner.json` heartbeat,
  `threads-<uuid>.sock` and `threads/cursor`.
- **R6, exactly once.** A diff whose quote matches more than once is refused ("ambiguous: quote
  more context"). Section ids are `s<n>` in outline order, per checkpoint.
- **R7, the panel** replaces the rail inside the inspector at up to 640 pt.
- **R8, thread commands (§5 "Commands").** Thread-only commands go to `threads/commands.jsonl`,
  read only by ThreadRunner, not to the tape. Only `applyThreadDiff` and `note` reach the tape's
  `commands.jsonl`. `applyThreadDiff` carries the whole edited plan, like `editPlan`; there is also
  `ThreadCommand.decideDiff` to record ✓ and ✗.
- **R9, canvas inbox.** `ThreadCommand.message` carries optional `source`, `messageID`,
  `elementID`, `subjectRevision`; ThreadRunner dedupes on `messageID`. Conformance is P2b's.
- **No `threads` capability in `tape.json` (§5).** ThreadRunner is the same `flightdeck` binary as
  IntakeRunner in the same bundle, so no older runner can meet the command.
- **Accept (§5).** An edited accept (`editedMarkdown`) is an accept, and its markdown is the
  `applyThreadDiff` markdown. The app appends `applyThreadDiff` before `decideDiff`, composed on the
  newest queued edit of the head under the commands lock (`TapeStore.appendCommand(composing:)`);
  auto-accept composes the same way. IntakeRunner records the thread and diff on the edit
  (`plan.user.threads.json`). A diff from an older checkpoint applies when its passage is still
  on the head exactly once; otherwise it is stale.
- **Turn seqs never change; dividers display before the first turn that read their version.** A
  divider gets the next free seq, once per head; display order puts it before the first turn whose
  checkpoint is at or past its head.
- **Runner callers get least privilege.** A runner's token is refused every command and request
  (`out_of_scope`), its own intake's included. Agents a runner spawns — thread agents and round
  seats — carry a caller value the socket reads as invalid, never the runner's token and never none.
- **Rounds read thread decisions (§11)** as "What the human decided in ask threads since the last
  round": each unresolved thread with a turn that ended after the head round STARTED (ruling
  A-I2; a checkpoint with no recorded start falls back to its landing). A turn that ends while a
  round runs reaches the next round. A mid-round accept's `plan.user.threads.json` source is
  carried forward with its edit, so `acceptedEdit` holds on the new head.
- **Phone answers a thread with `intake.thread.answer`** (§10's table gains it): `{id, token,
  threadID, answers, turn?}`. `turn` is the seq of the turn whose questions are answered; the Mac
  refuses `stale_questions` when it is not the newest turn, or when no turn asks. `turn` is
  additive: an older phone omits it.
- **`intake.thread.get` is a `FleetRequest`, not a command**, answered by the `intakeThread`
  server frame carrying a `WireThreadPage`; it is a read, permitted at every scope.
- **`ThreadStatus.answering`** is the status of a thread whose turn is queued or running.
- **A stale accept is refused** (`diff_stale`) on the Mac and the phone, unless an earlier ✓
  already put its `applyThreadDiff` on the tape (that edit is what made it stale); then the retry
  records the decision. The phone keeps Accept on such a diff while its own ✓ is unacked (C-5).
- **A thread the phone opens starts on the intake's integrator** (agent, model, effort), as a Mac
  thread does by default.
- **ThreadRunner keeps its runner token** (`FLIGHT_DECK_CALLER`, `intake-runner:`); the agents it
  spawns get the invalid caller value (see "least privilege" above).
- **Retry keys are per decision (C-I1).** The phone's retry token for a diff is keyed on
  `(diff, accept)` and for answers on `(thread, turn)`. A draft that opens a thread or replies keeps
  its first send's token for every Retry, past the 60 s retry window (C-6).
- **An accepted diff is the plan the editor shows from the moment it is queued (A-I3, B-C1).** The
  editor loads the newest plan queued for the head (`editPlan` or `applyThreadDiff`, whichever is
  later), so an accept later than the editor's own last send supersedes it, and the editor reloads
  when a thread accept is queued (`IntakeService.threadEditStamp` is in its key), not only on a new
  checkpoint, mode or head. A hand edit typed on a load older than the head's current plan is
  three-way merged onto it (line-wise replay when `git merge-file` calls adjacent lines a
  conflict), whatever the accept's source: the Mac's ✓, Accept edited, the phone's ✓ or
  auto-accept.
- **Trash and Discard stop ThreadRunner (A-I1).** They append `ThreadCommand.stop` to
  `threads/commands.jsonl` when its heartbeat is fresh, wait for the heartbeat to stop (Trash holds
  the folder meanwhile), SIGTERM the pid after a 5 s grace, and stop waiting after a second one.
  ThreadRunner exits when the stop folds or its intake folder is gone, checked every loop. No store
  write creates an intake's folder (`IntakeDirectory`); only `IntakeStore` does.
- **Send and resolve (⌘⇧↩) answers first (B-I3).** A `resolve` folded while the thread has a turn
  to run is held (`resolveAfterTurn`) and lands when that turn ends.
- **Minor rulings.** A decided diff is never overwritten by a turn's copy (A-4). ThreadRunner
  writes `threads/runner.exited` on exit, and an exit newer than the spawn ends the controller's
  15 s spawn grace (A-5). A hand edit that restores a diff's old text and drops its new text drops
  that thread's source (A-6). On the Mac a message or answer carries the draft's id as its
  `messageID`, and the same text still unfolded for the thread is the same press (A-7).
  `WireThreadTurn.errors` and `checkpoint` decode as optional, defaulting to `[]` and 0 (C-7).
- **The unit gate.** A full, unfiltered `scripts/test-unit.sh` runs `scripts/test-logic.sh` first
  and fails if it fails; a filtered run does not (C-I2).

## 18. Errata from P2a (what was built where the spec differs)

These bind over the sections above. V-R1–V-R6 are the P2a plan's rulings
([plan](../plans/2026-10-31-planning-v2-p2a-visual-foundations.md)); the rest are rulings made
during the build.

- **V-R1, the block in the editor (§8).** Not an `NSTextAttachment`: the styler hides the
  block's source lines at a fixed paragraph height and `VisualBlockOverlay` lays a
  `VisualBlockView` over them, as tables are laid. The text view lists the views among its
  accessibility children.
- **V-R2, loading (§8).** No `loadFileURL`: a `WKURLSchemeHandler` serves `fdvisual://<id>/r<n>/…`,
  only files the revision's manifest lists, from a non-persistent store, and cancels every other
  scheme, which turns networking off.
- **V-R3, fidelity references (§12).** Written by code, not the agent: `NewBead.visualRefs`,
  `BeadWriter` appends the section, and `ChangeSetValidator` refuses `unknownVisual`.
- **V-R4, the export commit (§12).** `RepoCommitter`: `git status` on the folder (any change
  refuses), write, `git add -- <folder>`, `git commit -- <folder>`. It runs in `runRelease` before
  `ApplyPlanner`. Deletes, writes and rollbacks go through directory descriptors opened without
  following links; ignored, hidden (`assume-unchanged`, `skip-worktree`) and symlinked paths refuse,
  and a folder without this intake's `.flightdeck-intake` marker is never taken over (the slug
  moves to `-2`). An identical re-release is not an error.
- **V-R5, Mermaid (§8).** Vendored at `Resources/Visuals/mermaid/mermaid.min.js`, Mermaid 12.2.0,
  checked against the SHA-256 in `manifest.json` at load. It adds about 5.5 MB, not 3.
- **V-R6, fetch (§10).** Not `visual.fetch(part: snapshot|bundle)`: `intake.visualFetch(id,
  visualID, revision, part, offset, limit)` answered with `WireFileChunk`, gated by the `visuals`
  flag.
- **No bundle (R-I3).** A revision is a set of files. `WireVisualRef.files` lists each with its
  size and SHA-256; `part` is `file:<path>` or `snapshot@<state>-<size>`; the phone caches by
  `(visual, revision, path)` after checking the hash. `WireVisualRef` also carries `sizes` and
  `aspect` (from the default snapshot's PNG header). A revision's files add up to at most 10 MB,
  64 files at most on the phone.
- **Visual ids (R-I5)** are lowercase ASCII `[a-z0-9][a-z0-9._-]*`, at most 64 characters: an id
  is a folder name.
- **The store hands out bytes, not paths.** `VisualStoreReading.read` returns a slice read from a
  confined, `fstat`-checked descriptor; it refuses hard links, a size that differs from the
  manifest's, and files over 10 MB.
- **Checkpoint block states (§7, R-I7)** are `checkpoints/<n>/visuals.json`, keyed by id, written
  by IntakeRunner when it lands a checkpoint, absent for an intake with no visuals.
- **`knownVisuals`.** Every change-set check passes the head plan's non-pending visual ids that
  have a block state on that checkpoint (`visuals.json` first, `block.json` as the fallback) and a
  primary that loads, `Set()` for none (triage included). The strict op schema lists `visualRefs`
  on every op. Encode and the polish family get the catalogue; a polish `replace` that leaves
  `visualRefs` null keeps the task's refs, and `[]` drops them.
- **Release refuses a missing visual.** A block whose visual has nothing stored refuses the
  release with its id named, instead of exporting a note and writing tasks beside it.
- **Comps (for P2b, agreed with the canvas session).** A comp revision is final only once
  export-checkpoint has written `r<n>/export/` and its snapshots are stored. Release, the phone and
  thumbnails read the stored export and never re-export; export-checkpoint refuses
  `version_missing` once the app's renderer moves on. Re-rendering old checkpoints is a follow-up.
- **No `pins.json` for Mermaid (§7, §12).** Pins arrive with P2b comps; a Mermaid visual has no
  pins, so its revision folder and its export carry no `pins.json`.
- **Final review rulings.** A citation of a visual the plan no longer has, or of a state its
  visual lacks, is dropped at validation with a warning, never a failure; a `replace` that leaves
  `visualRefs` null keeps them and `[]` drops them. A project in a subfolder of a git repo releases
  into `<project>/docs/plans/<slug>/`, committing only that folder; a project in no repo is
  refused. Any `.git`-named path component (any case) is refused in a manifest and in an export.
  A manifest entry of size 0 or less is refused.
- **The phone's viewer** blocks every non-`fdvisual` load with a `WKContentRuleList`. The Mac's
  live view needs the same rule list before P2b serves any page an agent wrote.
- **Interactive comps run their JavaScript on the phone (2026-11-01).** Script comes only from the
  revision's hash-checked files or inline in them (`script-src fdvisual: 'unsafe-inline'`, no
  `eval`); `fetch` reaches only the revision's files; workers, frames and plugins are refused.
  A document-start script in every frame removes WebRTC, sockets, server events, beacons,
  workers, camera, microphone and location, and an iframe hands out no window. Camera and
  microphone requests are denied without a prompt. Tests prove each route against a loopback
  server, with a control that reaches it. The comp's page still cannot reach the app. The phone
  shows no snapshot (Errata: wave 2 phone). A canvas comp runs live from its exported page (stream
  D), and interactive through the canvas player when its revision carries it (Errata: wave 2
  player). A comp from any provider that exports HTML with script runs.

## Errata: P3 core (2026-11-01)

What was built differs from §9 in these ways. The code and `docs/ARCHITECTURE.md` ("Visual providers") are the truth.

- **K-R1, parser.** `provider.toml` is parsed by `ProviderManifestParser` inside HostKit, beside `DelegateConfigParser`, because the TOML reader is internal to HostKit and IntakeKit cannot import it. Problems come back as `ProviderManifestIssue` values.
- **K-R2, trust.** `Sources/ProviderKit/` is compiled into the app and the CLI. The digest is SHA-256 over sorted relative paths, each with a NUL, an 8-byte length, the owner-exec bit and the bytes. Links, FIFOs and devices are refused. A failed permission read throws. Approvals are `{repoPath, providerID, digest, approvedAt}` in `provider-trust.json`. Approve must be given the digest the UI showed and refuses on a mismatch or over a corrupt file. xattrs are not hashed. `.DS_Store` and swap files are hashed, so they ask again. A data-only repo provider skips the digest.
- **K-R3, sandbox.** Generators run under `sandbox-exec`, and are refused when it is missing. Network is denied. `network = true` parses and is refused at run time. This goes beyond §9's "no network, timeout, folder only":
  - the generator runs from a private copy of the folder, re-hashed against the approval;
  - the profile also denies reads of the home folder and shared scratch folders, and denies `lsopen`, `appleevent-send`, `mach-lookup` and signals outside the sandbox;
  - fds are closed on spawn, and stdout, `out/`, `tmp/` and single files have size caps;
  - the whole process group is killed on timeout.
- **xcrun seed.** Each run starts with a copy of a Flight Deck-owned xcrun cache, never the user's `T/xcrun_db`, and the copy is never saved back. This keeps `git` and `swift` shims at about 0.15 s without exposing path history.
- **Pipe-holder kill.** `CommandRunner` now kills every holder of a run's pipes after a 1 s grace (SIGTERM, then SIGKILL) for every `processGroup` run in the app, not only providers. The old behaviour was a hang in the same cases. A late write from a same-group child is lost, and is reported on stderr.
- **K-R4, Settings.** The list is in the **Flight Control** tab, not "Planning". The on/off switch is per (source, id): `UserDefaults` key `visualProviders.disabled.v2`, entries `<source>:<id>`. §9 says a repo override wins only in that repo, so a bundled switch must not reach it. The `v1` key (ids only) is migrated. Approve is off while the trust file is unreadable, and "Move damaged file aside" is offered. Rows are keyed by source and folder.
- **K-R5, skill install.** `CodexDelegateSkill` is generalized to `CodexBundledSkill(name:)`, which copies a folder with a `.flightdeck-managed` digest sidecar and installs `delegate`, `peer-messaging` and `visual-provider`. It never follows a link and swaps a refresh in whole. A `.git` inside an installed skill folder counts as a user edit and freezes the folder, because a refresh would destroy a repo. Such a folder gets no auto-upgrade.
- **K-R6, `provider check`.** It is local, intercepted before the transport. `entry` is checked for path safety only, never existence, because the agent writes it in the draft (§9 step 5). A generator runs only with an explicit **`--run-samples`**, and the argv is printed first, against `samples/<kind>/`. It does not make a sample visual with a cheap model (§9, last bullet): that step needs ProviderHost and is deferred. Exit codes are 0 valid, 1 problems, 2 usage.
- **Deferred from §9:** `ProviderHost` (providers are not called by planning yet), the bundled provider folder and `fd.comp.canvas`.

## Errata: wave 2 confine (2026-11-03)

Stream C: planning agents' reads are confined to the repo and the workspace. The code
(`Sources/IntakeKit/AgentSandbox.swift`) and `docs/ARCHITECTURE.md` ("Agent confinement") are the truth.

- **C-R1, one sandbox for every planning agent.** Round seats (`RoundExecutor`), thread turns
  (`ThreadTurnExecutor`) and triage (`SystemHeadlessRunner`'s `confinement:` overload) run their CLI
  as `sandbox-exec -D … -p <profile> <cli> <argv>`. A missing `sandbox-exec` refuses the agent with
  the reason (K-R3's rule); it never runs unconfined. The rule compiler and the capability-index
  refresh are not planning agents and are not wrapped (follow-up).
- **C-R2, the profile.** `(allow default)`; reads denied in the home folder (from `getpwuid`, never
  `$HOME`), every folder under `/Users`, shared scratch (`/private/tmp`, the per-user
  `/var/folders` area, `/private/var/tmp`), `/private/var/run` and `/Volumes`, then allowed back
  in the policy's readable and writable folders, a linked worktree's common `.git`, the CLI's
  install, and `rg`/`git`/`br`/`bv` when they live under home (the file, never its folder). The
  user's git config is never granted (C-R8). Writes denied except the run's private 0700 scratch, the writable
  folders and the tty/pty/null devices. Network allowed, but no local unix socket except
  `/private/var/run/mDNSResponder` (C-R10). `lsopen`, `appleevent-send`, the
  pasteboard and signals outside the sandbox denied. Every path is a `-D` define.
- **C-R3, the CLI's own state is the CLI's alone.** Its config, credentials and sessions are granted
  with `process-path` to its resolved binary only (claude also to `/usr/bin/security`, which it
  runs to read its keychain login), and only the launch may start those binaries (C-R9), so no
  process the agent starts can reach its login. Files a later,
  unsandboxed run would execute (codex `config.toml`/`hooks.json`/`rules`/`skills`/`plugins`/
  `packages`, grok config/skills/plugins/memory/install, agy settings/rules/skills) stay
  unwritable by anyone. Claude may write only `projects/` (transcripts).
- **C-R4, nested seatbelts give way.** A seatbelt cannot be applied inside another
  (`forbidden-sandbox-reinit`, measured), so codex's `-s read-only`/`workspace-write` and its
  resume's `sandbox_mode` become `danger-full-access` inside the profile, and agy's write-mode
  `--sandbox` is dropped. `HeadlessCommand.build` is unchanged; the wrapper rewrites.
- **C-R5, `writable`.** `HeadlessRequest.writable` and `ThreadTurnRequest.writable` (default empty)
  name folders the agent may write besides its scratch, for stream A's draft visuals. The
  integrator's work dir comes from `.writeInWork`.
- **C-R6, R1 superseded.** Grok threads get `run_terminal_cmd` with `--allow Bash`; OpenCode thread
  agents get `bash: allow`. The sandbox, not a command pattern, keeps them to reading.
  `HeadlessCommand.threadReadsFilesOnly` is false for every agent, so the Mac and phone headers
  no longer say "reads files only" and the thread prompt offers the reading commands.
- **C-R7, triage's caller.** Triage agents carry `FLIGHT_DECK_CALLER = thread-agent:none`, the
  fail-closed value seats and thread agents carry, and run in their own process group.
- **Measured cost:** 11–18 ms added per launch (median of 30, `sandbox-exec` profile compile and
  exec), plus up to 0.8 s on a turn's first `git` call, whose xcrun cache starts cold in the
  fresh scratch (0.01 s after).
- **Superseded gap:** `br` read verbs used to fail inside the sandbox (they take `.beads` locks
  even to read); C-R11 gives each launch a throwaway copy.

### Fix round 1 (security review C, 2026-11-04)

- **C-R8, git reads no user or system config (review C-1).** A repo's committed `.gitattributes`
  could name a diff driver, textconv or filter from the user's `~/.gitconfig`, so an allowed
  `git show` would run a configured command on repo bytes. Every launch sets
  `GIT_CONFIG_NOSYSTEM`, `GIT_ATTR_NOSYSTEM` and `GIT_CONFIG_GLOBAL` (a scratch file holding
  `safe.directory` alone), drops inherited `GIT_CONFIG_*`, `GIT_EXTERNAL_DIFF`, pager, ssh, askpass
  and editor variables, and passes `GIT_CONFIG_COUNT` overrides that beat repo config too:
  `core.fsmonitor=false`, `core.hooksPath`, `core.attributesFile` and `core.excludesFile` set to
  `/dev/null`, `core.pager=cat`, an empty `diff.external`.
- **C-R9, only the launch starts the binaries that hold the login (review C-2).** The CLI is
  exec'd by `sandbox-exec` alone; its helper (claude's `/usr/bin/security`) by the CLI alone. A
  shell cannot re-run the CLI by path or through a link, nor run `security`; a copy runs with no
  rights, since `process-path` follows the path; the sandbox refuses to make a hardlink to a
  guarded binary (all measured). codex applies patches in-process, so the codex process itself
  writes only `CODEX_HOME` (`cliWritesOwnFoldersOnly`); its shell writes the scratch and the work
  folder, and an integrator turn still writes its file (measured).
- **C-R10, no sockets, no inherited secrets (review C-3, C-6).** The environment is an allow-list:
  `SSH_AUTH_SOCK`, `SSH_AGENT_PID`, `GPG_AGENT_INFO`, every `*_SOCK`/`*_SOCKET`, and every token,
  API key, secret or password variable are dropped, as is anything not listed. Outbound unix-socket
  connects are denied except DNS's. `/opt` and `/usr/local` stay readable: measured, they hold only
  public CA certificates and Homebrew's public signing key.
- **C-R11, a throwaway task database (review C-4).** Each launch copies the project's `.beads` into
  its scratch as `.beads` (database snapshotted with `VACUUM INTO` from a read-only open) and sets
  `BEADS_DIR`/`BEADS_DB` to it. `br` read verbs work; FD stays the only writer of the real one.
- **C-R12, the sign-in check is confined too (review C-5).** A gemini seat's `agy models` preflight
  runs inside the sandbox, with nothing writable.

### Fix round 2 (security re-review C, 2026-11-04)

- **C-R13, the task copy follows no link (N-1).** `copyTaskDatabase` opens the readable folder
  component by component with `O_NOFOLLOW`; `.beads` must be a real folder of regular files
  (64 MB at most), each opened `O_NOFOLLOW` and checked to be the inode it was listed as;
  `beads.db` is opened with `SQLITE_OPEN_NOFOLLOW`, its and `.beads`' device and inode checked
  before and after `VACUUM INTO`. A link, a folder (except `br`'s own `.br_history/`, left
  behind) or too much data gives the agent no copy, and the reason is logged.
- **C-R14, no loopback (N-2).** `(deny network-outbound (remote ip "localhost:*"))` covers
  127.0.0.1, ::1 and `localhost` (measured). SBPL names no other host, so the Mac's own LAN
  address is left to its firewall (measured unreachable here even from outside). No CLI needed
  a loopback port (a real turn on all five, measured).
- **C-R15, no bare repository (C-1).** `safe.bareRepository=explicit` joins the git overrides.
- **C-R16, no CLI's own file tool reads its login (C-2, open item 2).** Measured with a decoy in
  each CLI's login folder: agy and grok read it; claude (`--restricted`), opencode
  (`external_directory`) and codex (no in-process read tool) did not. grok now denies its file
  tools its home (`Read(<grok home>/**)`, `Read(**/.grok/**)`; `Read(~/**)` does not work).
  agy has no setting that confines its file tools, so it is refused as a planning agent
  (`AgentSandboxError.toolsReachLogin`, "Pick another agent for this slot.") until it has one.
- **C-R17, the CLI's writable home is an allow-list (N-4),** measured per CLI by replaying a
  real turn with home writes refused until it answered and ran its shell. See
  ARCHITECTURE.md, "Agent confinement", for the lists.
- **C-R18, a withheld login is named (N-5).** An `authExpired` pause on a round seat or thread
  turn names the API key, Bedrock or Vertex variables the allow-list withheld (names only) and
  says to use the CLI's own login.
- **N-3 (other processes' environments readable through `KERN_PROCARGS2`)** is waiting on
  The maintainer's decision; seatbelt cannot close it (the re-review measured every rule).

### Fix round 3 (security re-review 2, 2026-11-04)

The sandbox is now the fallback when no container runtime is present (stream F); it must still
not leak.
- **C-R19, loopback by IPv4, no IPv6 (N-2).** `[::ffff:127.0.0.1]` and `[::ffff:<LAN>]` passed
  `(remote ip "localhost:*")`. The profile now has `(deny network-outbound (remote ip4
  "localhost:*"))`, which also covers the Mac's own IPv4 addresses (measured by the re-review,
  correcting C-R14's firewall note), and `(deny network-outbound (remote ip6 "*:*"))`. Every CLI
  still signs in and answers over IPv4; none needed IPv6. An IPv6-only network would break them.
- **C-R20, grok's deny rules hold through links and case (C-2).** Measured on grok 1.0.30:
  `read_file` was refused a decoy in `GROK_HOME` through a link in the turn's writable folder, a
  committed relative link and the upper-cased `.GROK` path. grok keeps its shell.
- **C-R21, codex cannot alter another session's shell snapshot (N-4a).** Every snapshot already
  in `CODEX_HOME/shell_snapshots/` at launch is protected by name; codex may only add its own.
  codex has no setting for the folder, and with `--disable shell_snapshot` it often offers no
  shell, so the folder stays writable for new files.
- **C-R22, the task copy is capped at 2,000 entries (N-1a)** as well as 64 MB.

## Errata: wave 2 container (2026-11-04)

Stream F: planning agents run in Linux containers. This is the maintainer's "containers before shipping"
for N-3. The code (`Sources/IntakeKit/AgentContainer/`) and `docs/ARCHITECTURE.md` ("Agent
confinement") are the truth. The spike's numbers are in
`docs/superpowers/research/2026-11-04-agent-containers.md`.

- **F-R1, containers first.** Round seats, thread turns, triage and the sign-in check call
  `AgentSandbox.confine`. With `docker` running (OrbStack or Docker Desktop) and the image built,
  the agent runs in a fresh container. On a Mac with no runtime installed (no `docker` command and
  no runtime socket), it runs in stream C's sandbox, and the launch records why. **On a Mac with
  a runtime installed, it never falls back** (the maintainer's ruling on re-review 3, N-2b: the sandbox
  cannot keep an agent off the runtime's bridge, where an unauthenticated container service was
  reachable). A runtime that doesn't answer, an image still building or failed, or a login that
  can't be handed over refuses the agent with the reason
  (`AgentSandboxError.containerUnavailable`), for example "Docker or OrbStack is installed but
  not answering: start it, then try again". Apple's `container` CLI is not supported (it is not
  installed on the Mac this was measured on).
- **F-R2, the image** is built by Flight Deck from the committed Dockerfile. Every input is pinned.
  The tag is `flightdeck-agent:<hash>`. The build runs in the background on first use and after
  any change. Until it is done, agents are refused with the build step in the reason.
- **F-R3, nothing of the Mac's but the mounts.** The repo and the workspace are read-only (a
  worktree's main `.git` too). The writable folders (A's draft) and the scratch are read-write.
  The agent also gets its own persistent home, one per agent, account and project, and the
  turn's login folder. Each Mac path keeps its path inside, so no path translation exists.
  Measured: no Mac process (5 visible against 1,668), no secret-named variable (0 against 953),
  no keychain, ssh-agent, home or `/Volumes`.
- **F-R4, network to the internet, never to the Mac.** `fd-agent-init` drops private,
  link-local, carrier-NAT and gateway addresses and the runtime's host names before it gives up
  root. Measured with beacons on the Mac: `host.docker.internal`, `host.orb.internal`,
  `0.250.250.254`, the LAN and Tailscale addresses and `opencode serve` were all reached without
  it and all refused with it. API hosts are still reached.
- **F-R5, logins.** Each turn gets only its own CLI's login, refresh token removed. It moves off
  the Mac into root-owned memory in the container as the container starts. Every shell, `rg` and
  `git` the CLI starts runs under Landlock with no access to it. The CLIs are execute-only, so
  their `/proc` entries are closed to their own shells. A login that expires within 30 minutes is
  not handed over, and the agent is refused until its CLI has refreshed it on the Mac.
- **F-R6, agy stays refused.** Its in-process `view_file` has no confining setting, and the agy
  process must read its login, so a container does not change C's ruling.
  *Superseded 2026-11-26 for containers:* agy goes through the proxy by name (F-R9 with Google's own
  hostnames, `AgentProxyPlan.byName`), so the login its file tools can read is the placeholder.
  The micro-VM still refuses it.
- **F-R7, records.** `RunRecord` and `ThreadTurn` gain optional `confinement` and
  `confinementNote`. The Mac thread header shows "in a container" or "sandboxed".
- **F-R8, lifecycle.** The container is fresh for each turn and removed after it (`--rm`, then
  `docker rm -f` on cleanup). A stopped turn's container is removed by name. A container whose
  runner has gone is removed at the next launch. Each CLI runs under a 3-hour ceiling.
- **N-3** is closed for every agent that runs in a container. It stays open for the sandbox
  fallback, which now runs only on a Mac with no container runtime installed. N-2b cannot arise
  there.

### Security round 1 (review F, 2026-11-04)

These supersede F-R3's persistent home and F-R5. Each finding was reproduced with decoys against
the shipped image first (`scripts/agent-container-review-f.sh`: F-1, F-2, F-3, F-5 and F-6 all
RED).

- **F-R9, the login never enters the agent's container (F-1).** Each turn has two containers on
  an `--internal` Docker network. The proxy holds the real token, passes to the CLI's one API host
  with the auth header set, and logs no request, header or body. The agent holds a placeholder login, is
  pointed at the proxy by the CLI's own setting, and reaches nothing else. claude, codex and grok
  answer this way (spike: `scripts/agent-proxy-spike.sh`). codex needs HTTPS, so the proxy makes a
  per-turn CA that only that turn's agent trusts. opencode reaches its API (its own models only).
  agy can't and is refused. The Landlock wrapper is gone (F-6): nothing in the agent's container
  is left for it to guard.
- **F-R10, a fresh home every turn (F-2).** The home is a tmpfs, seeded with the placeholder and
  the CLI's session files. After the turn, only the CLI's named session folders come back, file by
  file: regular files of 64 MB at most, written 0600 into Flight Deck's store. Config, plugins,
  hooks, `AGENTS*.md` and `bin/` never cross a turn.
- **F-R11, no link is followed on the Mac (F-3).** The seed, the import and every turn folder's
  removal are descriptor-relative and no-follow.
- **F-R12, a reproducible image (F-4).** Debian packages come from snapshot.debian.org at
  2026-11-01T00:00:00Z. The base image and every download stay pinned by digest.
- **F-R13, nothing outlives Flight Deck (F-5).** Both containers stop themselves 45 s after
  Flight Deck's heartbeat stops. Orphaned containers, networks and turn folders (a staged login
  among them) are removed at the next launch.
- **F-R14, build progress shows (F-7).** "Preparing the agent image… N%" appears in the thread
  header while the image builds.

### Security round 2 (re-review F, 2026-11-04)

Each item was reproduced RED with decoys against the shipped image first
(`scripts/agent-container-rereview-f.sh`).

- **F-R15, only the turn's agent reaches its proxy (NEW-1).** The proxy's way out is a per-turn
  bridge with inter-container traffic off, never Docker's default bridge. Its firewall accepts
  connections from the agent's subnet alone and drops the network's gateway, which the runtime
  routes other containers through.
- **F-R16, the proxy passes inference paths only (NEW-2).** Each CLI has an allow-list measured
  from a real turn. Everything else, including codex's `wham/*` (cloud tasks, remote control,
  credits) and claude's `/v1/code/*`, gets a 403 at the proxy and is logged by path.
- **F-R18, codex's routing check, by the maintainer's ruling.** Measured on codex 0.166.0: a turn answers
  only once `GET /backend-api/wham/accounts/check` ("workspace routing discovery") goes through.
  codex's proxy passes exactly that: GET only, the exact path, no query string, the response
  unchanged. Every other `wham` path, and POST, HEAD, a query or a suffix on that one, gets a 403
  at the proxy. Cost if wrong: an agent can read the user's ChatGPT workspace routing information
  through that GET.
- **F-R17, the watchdog can't be starved (F-5).** Its loop forks nothing and fails closed. The
  heartbeat is a counter, so the Mac's and the VM's clocks need not agree. Flight Deck also reaps
  orphans when it starts.

### Final review (2026-11-04)

These bind over F-R8, F-R10 and F-R13.

- **F-R19, a live turn's folders are never swept (W-1).** Each turn writes `<scratch>-owner`, its
  runner's `pid:start`, before it makes its folders and removes it after them. A launch's sweep
  removes a turn's folders only once that runner is gone (the pid is dead, or its start time
  differs), at any age. A turn with no marker, from an older build, goes once its folders are ten
  minutes old and its heartbeat has stopped for as long. An unreadable marker keeps the turn.
- **F-R20, one session in, changed files out (W-2).** A turn's fresh home is seeded with only the
  session it resumes (`AgentSandboxPolicy.resumeSessionID`; claude's `<id>.jsonl`, codex's rollout
  ending in the id, grok's `<project>/<id>/` folder) and the files all sessions share (grok's
  prompt history, opencode's one database). A new session is seeded with none. At teardown only
  the files that differ from the seed, or are new, go back into the store, under the store's
  `flock`, and a file the store holds with a later time is kept: the newer write wins. A session the
  turn didn't touch is never written back. Opencode's one database still races between overlapping
  turns (`docs/FOLLOWUPS.md`).
- **F-R21, the store is pruned (W-2).** At startup, sessions no intake names (any `…sessionID` in an
  intake's JSON files) and older than 30 days are removed; then, over 1 GB, the oldest go,
  unreferenced before referenced, never one written in the last day. Shared files are never
  pruned. One log line says what was removed, and says so when nothing was or the age step was
  skipped because the intakes could not be read.
- **F-R22, thread turns read the plan's visuals (W-3).** A thread turn on a plan with visuals gets
  that intake's `visuals/` read-only (a read-only mount in a container, a read folder in the
  sandbox), as round seats and visual jobs already did, so the sources and snapshots `visuals.md`
  lists open. No other intake's visuals are reachable.

## Errata: wave 2 A (visuals)

Agents make visuals (P2a-integration and P3-integration). These bind over §5, §7–§9, §11 and §14.
The code and `docs/ARCHITECTURE.md` ("Visual providers") are the truth.

- **W2A-1, the visual ops (§5).** `makeVisual {visualKind, visualID?, brief}` and `addAlternate
  {visualID, visualKind, brief, reason}`. The field is `visualKind`, not `kind`: `kind` stays the
  note kind's closed enum in the strict schema. A stored `makeVisual` in the spec's `kind` shape
  still decodes. §5's `anchorSection` is dropped: the block goes after the thread's anchored
  paragraph (the plan's last one for a whole-plan thread), as an auto-accepted thread diff. A
  visual asked for with no id is named `<kind's last word>-<6 hex>` from (thread, turn, action).
- **W2A-2, a visual job is its own agent run (§9 step 3).** The turn that asks returns the action;
  ThreadRunner then resumes the same session once more with the kind's instructions inline and
  Write confined to `visuals/<id>/draft-<n>/`. A round's request runs on the intake's integrator in
  a fresh session. Jobs live in `visuals/<id>/jobs.json` (not `visuals/requests.jsonl`), states
  `suggested | queued | running | done | failed`.
- **W2A-3, scoped Write (§5).** `HeadlessAccess.threadWrite(draft)`: claude gets `Write`/`Edit`
  allowed by `Write(//<draft>/**)` rules under `dontAsk`, grok the integrator's `Edit(<draft>/**)`.
  Codex, gemini and OpenCode are refused by `HeadlessCommand.build` and see every kind as "this
  agent can't make visuals". Read access is exactly `.threadRead`'s, so stream C's `sandbox-exec`
  wrapper composes with it. `test-adapters.sh` gains `write.scoped` and `image.read` (cheap tier).
- **W2A-4, ProviderHost (§9)** is in `Sources/ProviderKit/`, injected into ThreadRunner and
  `RoundExecutor` by the `flightdeck` process through `VisualProviderHosting`; validation
  (`VisualDraftValidator`) and finalizing (`VisualRevisionWriter`) are IntakeKit's, shared with
  `provider check --sample`. Validation also refuses links, hard links, empty files, `.git`, and
  more than 64 files (§18). "Declared states exist" means: each state `visual.json` names is one
  the kind lists (when it lists any), and an `html` or `svg` entry has an element with that id.
  XML namespace URLs are not external references.
- **W2A-5, alternates live in `block.json`.** A revision never changes, so `BlockState` gains
  optional `alternates: [VisualAlternate]` (kind, reason, by); readers fall back to the primary
  manifest's list. Make primary moves the old primary into that list.
- **W2A-6, snapshots (§8).** The app draws them into `visual-snapshots/<id>/r<n>/` (its own inbox)
  and appends `ThreadCommand.snapshots`; ThreadRunner checks each PNG and adds it to the revision,
  listing it in the manifest. That is the one change a final revision takes: no listed file
  changes. The app looks each tick for the shaping intakes, once per revision per session.
- **W2A-7, the Mac's live view** loads the phone's content rules (`VisualContentRules`) and fails
  closed when they can't compile. An `svg`/`png` entry is shown as an `<img>` page; an `html`
  entry is not drawn on the Mac yet.
- **W2A-8, rounds (§11).** Offered visuals only when the plan has some or the round's integrator
  (by rotation) can use a kind; prompts and schemas are byte-identical only when neither holds. With
  the bundled providers that means every round on a claude integrator gains the visual paragraph;
  reviewers get the visual schema only when the plan has a visual. The integrator's schema gains
  `visualRequests` and `alternates` (`RoundSchemas.integrateSchema(clustered:visuals:)`), a
  reviewer's `ProposedChange.visual {visualID, target}`. `RoundVisualRules` refuses a request for a
  visual already made or with no `pending` placeholder, and an alternate for a visual not made; a
  plan that deletes a visual block pauses the round. The record is
  `checkpoints/<n>/visual-requests.json`, with the seats that read sources only (every adapter but
  claude, `HeadlessCommand.readsImages`). ThreadRunner reads each checkpoint's record once
  (`visuals/rounds.cursor`).
- **W2A-9, approvals and the triage offer (§11, D11).** Triage's question has id `visual-offer`;
  option ids are kinds (`<kind>#<n>` for a second of one kind). Options get
  `StructuredQuestion.Option.cost`, and the cost is shown in the option's detail so an older phone
  sees it. "Scaled by the chosen model's price" is a coarse family factor on seconds and tokens
  (`VisualOffer.scale`): there is no price table. A "Make it" also approves its kind
  (`visuals/approved.json`).
- **W2A-10, `provider check --sample`** uses claude's Haiku (the cheapest model whose Write can be
  confined) and runs only for a provider that passed.
- **W2A-11, the bundled providers** are in `Resources/VisualProviders/` (app and test bundles). The
  CLI finds them through `Bundle.main`, which is the app bundle from `Contents/MacOS`.
- **W2A-12, fix round 1 (review A1, A2).**
  - **Made means stored (A2-1).** A block counts as made when it has a block state whose primary
    loads, whatever its fence says. This supersedes §18's "non-pending" wording for encode's
    `knownVisuals`, the round catalogue and a thread's `visuals.md`. A thread's visual also loses
    `pending` from its fence through its own auto-accepted diff; a round's keeps the word.
  - **The head reads `block.json` (A2-2).** Display, release and rounds read the current block
    state; a checkpoint's `visuals.json` is only for viewing an older checkpoint.
  - **A revision is never replaced (A1-3, A1-4, A2-6).** Revision numbers and drafts are chosen
    under `visuals/<id>/.lock`, as is every `block.json` and manifest read-modify-write. `finalize`
    throws over an existing `r<n>`; a rerun that finds its revision published finishes the job.
  - **Unmade placeholders (A2-4).** A round's placeholder with no request kept comes out of its plan.
    Release refuses unmade placeholders by name and offers "Release without them" or "Keep them as
    notes". Make it (and Make primary) are taken in review, and the runner runs there.
  - **Grok makes no visuals (A1-1)** until a live probe proves its write confinement; its job would run
    with `--cwd <draft>`. Claude is the only agent that makes visuals. Streams C and F have landed
    and the ruling stands (final review W-4): grok, codex and OpenCode wait on a live `write.scoped`
    run inside a container, and agy is refused as a planning agent.
  - **Bookkeeping** is `visuals/.state/` (A1-7). Drafts may not hold Flight Deck's names (A1-6), are
    scanned whole (A1-9), and are capped while the agent writes (A1-14). A repo provider can't take a
    bundled kind id (A1-8). The triage estimate names its model and provider (A2-10).
  - **The prefill** for "＋ Another view…" asks for `addAlternate`, not §8's `makeVisual`: the block's
    visual already exists.
- **W2A-13, fix round 2.**
  - **One allocation rule (NEW-1).** Every new `r<n>` (an agent's job, a human's comp edit) takes
    `VisualDraft.nextFreeRevision` under the visual's lock: one past every revision, draft, job
    reservation and queued comp edit. The app saves a comp edit under a staging checkpoint
    `<visual>-edit-r<parent>-<token>` and sends `compEdited(…, revision: parent, staged:)`;
    ThreadRunner reserves the number on the queued edit, and the canvas retains the edit as
    `<visual>-r<n>`, so checkpoint and revision agree. An edited alternate stays an alternate.
  - **Owning a revision.** A manifest names the job (`VisualManifest.job`) or comp edit that made it;
    a crash rerun treats `r<n>` as its own only then, and otherwise takes a new number. A publish cut
    short after the manifest was written into the draft is finished (NEW-2), validated again first
    (W2A-14, R2-3).
  - **`pins.json`** is reserved in every draft, and a comp's draft loses any canvas reference,
    export or snapshot the agent wrote before the canvas runs (NEW-3).
  - **No thread turns in review or after (NEW-4).** Turns are refused in review, releasing,
    released, partially released and discarded, and run in every earlier state (triaging, needs
    answers, awaiting a choice, parked, shaping, failed, interrupted): `ThreadStore.takesTurns`. A
    queued turn waits for a send-back. Visual jobs, Make it, Make primary and snapshots still run in
    review and after.
  - **The head reads `block.json` everywhere (A2-2),** the release review's citation check and a
    thread's `visuals.md` included.
- **W2A-14, fix round 3.**
  - **A retained number names its edit (R2-1).** The canvas retains a staged edit as `<visual>-r<n>`
    labelled `<visual>-r<n> · <staging id>`. A `<visual>-r<n>` found with any other label is taken
    (an earlier edit that failed after the canvas kept it gave its number back): the edit takes the
    next free number, and keeps its own text.
  - **One writer per canvas head (R2-2).** ThreadRunner runs whatever moves a visual's canvas head
    one at a time per visual: an agent's comp job, a human edit made into its revision, and the
    restores both do. A head that moved after a restore (another writer, such as an open editor) is
    restored again, and a checkpoint is created only at the head the restore made, so no revision
    mixes two writers' changes.
  - **A draft's manifest is never trusted (R2-3).** A rerun that finds `manifest.json` in its draft
    removes it, checks the kind and the maker as for a new job, runs the whole validator on the
    draft, and publishes only what passes, with a manifest written from the job and the validator.
  - **An edit published but missing from the block is put in the block on the rerun (R2-4).**
  - **The block waits for the edit's own revision (R2-5):** one the block names whose manifest
    names the edit, whatever its number; never the revision it was made from.
  - **A failed edit shows on its block (R2-6)** as a "Your edit · Try again" tile with its reason.
    The staging checkpoint stays in the canvas, so Try again sends the same edit again, and the
    failure clears when it is folded. Each save takes a new staging id.
- **W2A-15, fix rounds 4 and 5.**
  - **An agent's comp is an attempt until it validates (R3-1).** Each attempt streams onto its base
    and is retained as `<visual>-job-<job>-a<k>`; the draft is exported from it and validated. Only a
    validated attempt is kept: `<visual>-r<n>` is retained there, labelled `<visual>-r<n> · <attempt>`,
    and the export, snapshots and `canvas.ref.json` are made from it. A retry goes back to the base
    and streams its new delta; every streamed record id carries the attempt's tag, so the engine never
    takes a retried record for one it has. `comp.ndjson` may hold only compact records.
  - **The base is the job's (R3-2, R3-4, W2A-16).** `VisualJob.base` is set when the job is made: the
    block's primary when it is a comp, else the newest comp in the block (never a non-comp primary,
    and never an alternate the human did not choose over a comp primary, NEW-8); nil when there is
    none. A job made before takes it when it runs and keeps it; one whose number another maker
    published takes it again. The maker gets it as an argument, never from the draft and never as the
    number before its own.
  - **The stream names its base (R3-3).** The first record's `at` is the head the base was settled
    to, so a head moved meanwhile (a human typing in an open editor) refuses the stream; the attempt
    settles again (three times at most) and then fails. A head that moved after the stream's last
    record is never retained either.
  - **A kept number someone else holds in the canvas** (round 4): the job takes the next number free
    on disk and in the canvas under the visual's lock, as an edit does. The move is recorded on the job
    before the draft moves, so a stop between the two adopts the draft. After eight numbers it fails
    saying which were held; an edit does the same.
  - **A failed edit can be discarded** ("Discard edit", `ThreadCommand.discardEdit`): its tile goes,
    and its staging checkpoint stays in the canvas.
- **W2A-16, fix round 6 (NEW-5, NEW-6).** Every agent comp attempt has a restorable base,
  `VisualJob.baseCheckpoint`, recorded before attempt 1: `<visual>-r<base>`, or with no comp in the
  block (a visual's first comp, a comp alternate of a Mermaid primary) the job's anchor
  `<visual>-job-<job>-base`, retained at the canvas head the first time and reused by every later
  attempt and by a rerun. (Round 7 emptied the root for it with a `del` record; that was dropped
  with W2A-17, since a `del` tombstones the ids it removes and the atomic stream leaves a failed
  attempt nothing to empty.) Every attempt, and every settle round within one, goes back to it before it
  streams, so attempt k never builds on attempt k-1 and a partly committed stream leaves nothing
  behind. A create refused during keep (the head moved) goes back to the attempt and creates again,
  three times at most, without running the agent.
- **W2A-17: agents make no canvas comps until the canvas's atomic stream (NEW-7 ruling).** On the
  engine a restore and a `del` tombstone node ids, so an agent's retry, a resumed stream or a new job
  over an earlier job's nodes can't add the same ids again. Until the engine stages a whole delta and
  commits it only if it validates (a failed attempt then leaves no nodes and no tombstones), every
  `output = "canvas"` kind is offered as unavailable with "comps from agents arrive with the canvas's
  atomic stream" (`AgentComps`, read by `ProviderHost`), so the agents' catalogue, the round gates and
  the triage offer leave it out and a job that asks anyway is refused before anything streams.
  Diagrams are unaffected, and humans still edit and comment on comps (the P2b path). The attempt,
  base and keep machinery (W2A-15, W2A-16) stays behind the gate; the TODO naming NEW-7 in
  `CanvasCompMaker.makeAttempt` is where the atomic stream plugs in. Tests for the tombstone cases skip,
  naming NEW-7, while they fail.

## Errata: wave 2 comps (P2b, 2026-11-03)

What was built differs from §7–§8, §10 and §12 in these ways. These bind over the sections above.

- **The spike (§8, items 1–4) passed on master's canvas.** (1) A comp is created and streamed headlessly as the intake's runner
  (`ControlCaller.intakeRunner`), with no tab. (2) A revision mounts read-only at its exact checkpoint (`CanvasAttachmentModel.mount`
  reads the checkpoint's verified export) while a newer checkpoint is the head, and the head does not move. (3) A text-only edit keeps
  every element id (the r1 and r2 exports' `document.nodes` have the same keys). (4) An `export-checkpoint` bundle renders offline on
  iOS in the phone's real `VisualWebConfig` web view, through `fdvisual:` and the hash-checked cache, with the pinned kit stylesheet
  applied under both the page's own CSP and the viewer's. So §8's "the phone shows only snapshots for comps" no longer holds: the phone
  opens the comp's export page for the chosen state and size, live.
- **`CanvasCompMaking` is `CanvasCompMaker` over the `flightdeck canvas` verbs.** ThreadRunner runs the same binary it is
  (`FlightdeckCanvasCLI`): `create --intake --visual`, `stream` (the draft's `comp.ndjson` on stdin), `apply checkpoint.list` /
  `checkpoint.create <visual>-r<n>` (event id names the head, so a retry is the same command), `export-checkpoint --out <draft>/export`,
  `snapshot --out <draft>` (the default set, which is `VisualSnapshotPlan`'s). Exit 69 (no socket) is `appNotRunning`, "open Flight
  Deck to make comps"; `canvas_disabled` is `canvasDisabled`. A retry finds its checkpoint retained and streams nothing again. States
  and sizes are the export's screens and viewports with the defaults first.
- **`canvas.ref.json`** has exactly the `CanvasArtifact` keys (`CanvasCompRef` in IntakeKit). `createdBy` comes from the draft's
  `visual.json` `createdBy`, else `thread`.
- **A comp revision is recognized** by provider `fd.comp.canvas`, a `comp.*` kind, or a listed `canvas.ref.json`
  (`CanvasCompFiles.isCanvas`). Its entry is `export/<defaultScreen>@<defaultViewport>.html`.
- **Pins (§7).** `pins.json` is the one file of a final revision that changes, and it is never in the manifest's file list (so the
  web views are never served it). The app reads `annotation.list` (on a comment, and on entering comment mode), keeps the
  annotations made on the revision's checkpoint revision, and appends `ThreadCommand.pins`; ThreadRunner writes `r<n>/pins.json`.
  `VisualStoreReading.pins` reads it, confined like every other file; release exports it.
- **A human's restricted edit (D9)** is saved by the app as checkpoint `<visual>-r<n+1>` (`CanvasAttachmentModel.save`), then
  `ThreadCommand.compEdited` asks ThreadRunner to make revision n+1: a job in `threads/comp-edits/`, run beside the turns, which calls
  `CanvasCompMaking` on a draft with no NDJSON (export and snapshots only), writes the manifest (`madeBy: you`, `parent: n`) and puts the
  revision where n was in `block.json` (the ★ follows it). A job that fails leaves `<visual>-r<n>.failed` with the reason and ends,
  so a closed app never keeps the runner alive.
- **Comments (R9).** `IntakeCompInbox` is the app's `IntakeThreadInbox`. The comp's thread is the newest unresolved thread anchored to
  the visual, else a fixed name-based id per (intake, visual) that the first comment opens (on the integrator, anchored to the visual
  and the element). A comment to a resolved thread reopens it. Every command is checked against the whole log under its lock
  (`ThreadCommandStore.append(_:unlessPresent:)`), so one `messageID` is one line however often the canvas delivers it.
- **The Mac body (§8).** A comp block mounts `CanvasAttachmentView` (pickers hidden; the block header drives state and size) when the
  app's canvas is on; otherwise it shows the stored snapshots. The header gains a mode control, View / ✎ Edit text / Comment, while
  live. "Pins (n)" is not a separate button: Comment mode shows them. A `comp.flow` with more than one screen has a storyboard strip
  in its filmstrip slot: one tile per screen in order, each the stored picture at the block's size; a tile shows that screen.
- **Snapshots (§8).** `VisualRenderHost` never builds a page for a comp: it uses the stored snapshot the canvas took, and for a state
  and size the canvas did not take, `CanvasSnapshotter` over a copy of the stored export (layout proved final by measurement, since
  rAF does not run offscreen).
- **`comps` flag (§10)** rides on `visuals` (`WireIntakeDetail.comps`). With it the phone's viewer opens
  `export/<state>@<size>.html`, falling back to the defaults; without it a comp is any other visual.
- **Release (§12, §18).** Unchanged code path: `PlanExporter` copies the manifest's files, which for a comp are the stored `export/`
  and snapshots, plus `pins.json`; the comp README names the entry page. Nothing asks the canvas at release.
- **One canvas, two writers (review D, round 1).** An agent's revision n is a delta against n−1, so the maker first
  restores the head to checkpoint `<visual>-r<n-1>` (`restore.preview`/`restore.apply`, `preserve-compatible`, a new
  branch) when an unsaved edit or an older revision opened in edit mode moved it, and only then streams and
  checkpoints. A retained `<visual>-r<n>` counts as this path's own retry only by its label: an agent's checkpoint is
  labelled `<visual>-r<n> · agent`, a human save `<visual>-r<n>`; any other is "already taken by another edit". The
  human-edit path never creates a checkpoint ("not a saved edit"), and an `r<n>` on disk not made by this saved edit is
  a failure, never passed off as it. ThreadRunner still takes the human edit's n from the app (max + 1 is a follow-up).
- **The head plan shows block states as they are now** (`block.json`); an older plan shows its checkpoint's record.
  So a saved comp edit shows as soon as ThreadRunner lands it (the block watches for it), and the next save is n+2.
- **Staging (D-M1).** The app's canvas writes a human edit's export and snapshots into
  `threads/comp-edits/<visual>-r<n>.draft/`, a folder ThreadRunner names outside `visuals/`; ThreadRunner writes the
  manifest and moves it into `visuals/<id>/r<n>/`. A stop (cancellation) keeps the job queued; any failure removes the draft.
- **Release refuses an incomplete comp** (`PlanExporter.Failure.incompleteComp`): an entry page under `export/` and
  at least one snapshot must be stored. It never re-exports.
- **The Mac comp web view carries a content rule list** (`CanvasAttachmentRules`): the phone's shape, block every load
  and un-block the one source the view reads. That source is `file:` on the Mac (the verified export folder, read through
  `loadFileURL`), where the phone's is `fdvisual:`. No page loads before the list is on the view.
- **Comments in a transient state wait.** `IntakeThreadInboxError.later` (intake not shaping, or no integrator yet)
  keeps the canvas row queued without counting toward its uncertain limit; only a gone intake (unknown, released,
  discarded) refuses.
- **Bounds.** Each `flightdeck canvas` run has a deadline (180 s; the run is cancelled, which ends the process); pins are
  appended only when the list changed.
- **The phone and a future player script.** Superseded by "Errata: wave 2 player", which records how the player landed. As written for D: the export pages carry no script today. For a read-only player in `export-checkpoint`
  to run on the phone it must: be a file of the export (served by `fdvisual:`, so `script-src fdvisual:` allows it) or inline; use no
  `eval`; not need `frame-src` (the viewer's CSP is `frame-src 'none'` and `lockdownScript` removes `contentWindow`/`contentDocument`
  from frames, so ManagedHTML's sandboxed `srcdoc` previews are expected to be blocked there; not measured); fetch only revision files; and ship its
  navigation between screens as same-document state or as links to sibling `export/*.html` pages (navigation to `fdvisual:` is
  allowed). The export page's own CSP (`script-src 'none'`) must change for that page too.

## Errata: wave 2 phone (2026-11-03)

The maintainer: "I DO NOT WANT SNAPSHOTS ON THE PHONE, I WANT INTERACTIVE COMPS." These bind over §8, §10 and §18.

- **Nothing on the phone shows a snapshot.** `VisualLoader` fetches only the files a page runs from (`liveFiles`: every listed file but `snapshot.png` and `snapshot@<state>-<size>.png`). The snapshot fetch, the viewer's snapshot phase and the card's picture and thumbnails are gone. The Mac still renders snapshots for rounds, release and its own off-screen blocks; the wire still lists them and an alternate's states and sizes are still read from their names.
- **Diagrams are live on the phone.** `MermaidPageShell` and `MermaidLibrary` moved from the Mac app to FleetKit, so both apps serve the same page under the same policy (`script-src fdvisual:` only, no network). The phone's `VisualSchemeHandler` serves a revision whose files hold a `.mmd` (`diagram.mmd` first) as that page at `fdvisual://<id>/r<n>/`, fitted to the view, and `mermaid.min.js` and the bootstrap at `fdvisual://<id>/lib/` for that revision only. The library comes from the app bundle (`Resources/Visuals` is now in the iOS target, +5.5 MB) and is hash-checked against `manifest.json` on load; a tampered file is refused and the page says the library failed its check. The page has a viewport that allows 1–8× zoom, so the viewer pinches and pans a diagram.
- **Live cards and the pool.** `VisualBlockCard` runs the revision in a web view built from the same `VisualWebConfig` as the viewer, without touches of its own (a tap opens the viewer). `VisualLivePool` keeps at most four mounted, app-wide; a card asks on appear and gives the slot back on disappear, and the longest waiter gets it. A comp's page is laid out at its size's width and scaled to the card; a diagram is laid out at the card's width, because its page fits the drawing itself. Measured on the iPhone simulator: a diagram view mounts in 0.4–0.6 s (1.0 s for the first, cold) and costs 43–54 MB of web content footprint; a comp view 0.26–0.37 s and about 14 MB; the app's own footprint does not grow. Scrolling an 8-visual plan kept 4 live at most and laid out each 40 pt step in under 5 ms.
- **State, size and filmstrip on the card.** The state is the page's fragment, the size its query (and a diagram's drawing width), as in the viewer. The filmstrip is a row of chips, ★ on the primary and amber on an alternate, and picking one runs it in the card. An alternate with no files listed is a dimmed chip.
- **No new capability flag.** Nothing new is asked of the Mac: the same `intake.visualFetch`, fewer parts. The `visuals` flag still gates every visual.

## Errata: wave 2 player (stream E, 2026-11-03)

The maintainer: "I DO NOT WANT SNAPSHOTS ON THE PHONE, I WANT INTERACTIVE COMPS." A canvas comp on the phone is now the canvas player,
not a static page, whenever its revision carries the player. These bind over §8, §10, §18 and the wave 2 comps errata.

- **Export.** `CanvasCompMaker` passes `export-checkpoint … --player` when the `export-checkpoint` usage line of `flightdeck
  canvas --help` lists the option (the flag elsewhere in the help does not count), so a build without the canvas player still
  makes static comps. An export the CLI refuses for `--player` (`unexpected flag`/`unknown flag`) runs once more without it. `canvas.ref.json` gains an optional `player` (`export/player.html`),
  written only when the export's `checkpoint.json` declares `player:{entry,script,document,format}`, the entry is an `.html`
  page, and the entry and script are files of the export. The manifest's `entry` is the export's own `entry`: the static `export/<screen>@<viewport>.html`, or
  `export/index.html` from a player export that writes one.
- **Phone entry.** With the `comps` flag, a comp revision that carries the player opens `<page>?size=<size>#<state>` in the card
  and the viewer (the defaults when unset). `<page>` is the player entry the revision's `export/checkpoint.json` records
  (`player.entry`, when it is an `.html` page under `export/` and it and `player.script` are listed files), else
  `export/player.html`, else `export/index.html` (a later `--player` export also writes `index.html`, byte-identical to
  `player.html`, and makes it the export's `entry`), each only beside `export/player.js`; with none of these, the static page.
  The page is chosen once per revision, after its files are on the phone: `VisualLoader.playerPage` reads and parses
  `checkpoint.json` off the main thread and keeps the answer, and the card and the viewer only read that. The state and size switches change
  the hash and query; a state switch is a hash change in the running page, not a reload. A revision without the player opens its
  static page per state and size, still live. No new capability flag: the player is files of the revision the Mac already serves,
  and an older Mac never lists them.
- **Frames.** The navigation rule now looks at the frame. The top frame may load `fdvisual:` or `about:blank`; a subframe may load
  only `about:srcdoc` (the player's ManagedHTML frame) or `about:blank`; a navigation with no target frame (a new window) is
  refused. A frame with `src` never loads, even on `fdvisual:`. For a frame's load the policy also asks the frame, in the refusal's
  world, whether it is still there, and cancels the load when it is gone (`VisualWebConfig.decide`).
- **Frame refusal (review E fix round 1).** `frameRefusalScript` runs in its own `WKContentWorld`
  (`VisualWebConfig.refusalWorld`), at document start, in every frame. It shares the page's DOM but none of its prototypes, so
  page script that replaces `Element.prototype.remove`/`matches`, the Array iterator or `MutationObserver.prototype.observe`
  changes nothing it uses (each is tested). It removes, as it is added or changed (`src`, `sandbox`, `srcdoc`, `data`), every
  `iframe` but `<iframe sandbox="" srcdoc>` (no `src`, an empty token list) and every `frame`, `object` and `embed`, in the
  document and in every shadow root it can see. What is guaranteed, measured per frame: a refused frame is removed before its
  load can commit, and no script in it runs. WebKit has already asked the navigation policy about it (it asks as the frame is
  inserted, before any script can run); the policy finds the frame gone and cancels it, so only the player-shaped frames are
  allowed, start and commit.
- **Shadow roots.** The page-world `lockdownScript` (API removals unchanged, all non-configurable) now also, with primordials
  captured at document start: makes `attachShadow` always return an open root and mark its host `data-fd-shadow`, which the
  refusal watches; makes `setHTMLUnsafe` (element and shadow root) parse through `innerHTML` and `Document.parseHTMLUnsafe`
  through `DOMParser`, neither of which makes declarative shadow roots; and makes `document.write` and `writeln` do nothing,
  during load too (wider than "after load": the parser would make declarative roots from written markup at any time).
- **CSP.** `frame-src` stays `'none'`. Measured on the iOS simulator: WebKit draws an `<iframe sandbox="" srcdoc>` under a
  response policy of `frame-src 'none'` (srcdoc is not a fetch), so no wider source is needed. `script-src fdvisual:` (response
  header) and the player page's own `script-src 'self'` both admit `player.js` from the revision; the page fetches nothing (its
  document is inline).
- **The lockdown and the srcdoc frame.** The lockdown is still installed for every frame (`forMainFrameOnly: false`), but WebKit
  runs no page-world script in a `sandbox=""` frame, the lockdown included ("Cannot execute JavaScript in this document"). Nothing
  else runs there either, so there is nothing for it to lock down; the frame's loads are stopped by the rule list, the inherited
  CSP and the navigation rule. A frame shape that could run script is removed by the refusal before its load commits, except in
  the residual case below.
- **Size.** `player.js` is about 500 KB; `VisualLoader` fetches it in two `FileLimits.textChunk` chunks, hash-checks it whole and
  the cache keeps it under the 128 MB budget. A player export can hold up to 64 files, and the phone refuses a revision of more
  than 64 (`VisualLoader.maxFiles`); a revision adds its snapshots and `canvas.ref.json` to the export, so an export near the
  player's cap would not open on the phone (follow-up).
- **Residual.** A closed declarative shadow root written in the page's own HTML (not by script: every script route is closed
  above) is not seen by the refusal, and a script-running srcdoc frame in it runs (tested). A frame there still loads no URL: the
  response policy's `frame-src 'none'` stops a frame `src` before it is a navigation, and the navigation rule is behind it. It
  reaches nothing: the rule list and `connect-src` (tested against the beacon).

## Errata: wave 2 H (micro-VMs, 2026-11-04)

Stream H: planning agents run in Apple Containerization micro-VMs, the default runtime on macOS
26 and later (the maintainer's decision after stream G's spike,
`docs/superpowers/research/2026-11-04-agent-microvms.md` on `planning-v2-w2-containerization`).
The code (`Sources/IntakeKit/AgentContainer/AgentMicroVM.swift`, `AgentLoginProxy.swift`,
`AgentProxyRules.swift`, `AgentVMPins.swift`, `Sources/AgentVMHelper/`) and `docs/ARCHITECTURE.md`
("Agent confinement") are the truth. These override F-R1 where they differ.

- **H-R1, the runtime choice** (`AgentRuntimeChoice.choose`). The micro-VM when this Mac runs it
  (macOS 26 or later, Virtualization supported, the helper present, the supply published). Else
  Docker or OrbStack when one answers, as F. A Docker that is installed but failing refuses, as F
  (N-2b). On a Mac with neither installed, F-R1's sandbox fallback stands: the turn runs
  sandboxed, with the reason on the launch. A VM that is this Mac's runtime but not ready (still
  downloading, a failed or mismatched download, a VZ error) refuses the turn with the reason and
  its progress. It never falls back to Docker or the sandbox on that turn. (Corrected
  2026-11-04: an earlier draft of this stream refused a Mac with no runtime; the coordinator
  confirmed F's rule stands.)
- **H-R2, no network interface.** The VM has none. Its one way out is a unix socket relayed over
  vsock into the guest at `/run/fd-proxy.sock`, served by `AgentLoginProxy` inside the process
  that owns the VM. The proxy ports F's nginx rules (`AgentProxyRules`): one upstream host; the
  per-CLI allow-list (`ANY`, or `GET` with no query, F-R18); the path checked after nginx's
  normalisation and that checked path sent upstream (H-1); `Host` and `Authorization` rewritten,
  other credential headers dropped; `Connection: close` (a WebSocket upgrade passes as one); the
  body forwarded exactly as framed, never a request pipelined after it; an absolute URI, `CONNECT`
  or malformed request refused; only refusals logged, by method and path.
- **H-R3, the guest forwarder.** Guest root runs nginx on `127.0.0.1:8080` (and `:8443` for codex),
  forwarding to the socket; `fd-proxy` resolves to `127.0.0.1` in `/etc/hosts`, so F's
  `AgentLogin` settings work unchanged. Codex's listener uses a per-turn CA minted in the helper's
  memory (P-256, `TurnTLS`): the guest gets the CA certificate (its bundle), and the listener's
  certificate and key through the setup's environment. The CA key never leaves the helper, and
  nothing is written on the Mac.
- **H-R4, the VM's owner is `flightdeck-agent-vm`** (Contents/MacOS), the one executable that links
  Containerization and holds `com.apple.security.virtualization`. The runner starts it as the
  turn's process (`AgentLaunch.executable`). A stopped turn stops the VM. The VM dies with the
  helper (kill -9: gone in 10–15 ms, measured), and the helper ends its turn when its parent dies.
  There is no watchdog and no heartbeat.
- **H-R5, shares and root.** The policy's readable folders are shared read-only at their Mac paths,
  enforced by the host. The writable folders and the scratch are shared read-write, and the seed
  and session-out folders too. Nothing else is shared. A path named through a link is a link in the
  guest. The root is an APFS clone of one base ext4 per turn. The home is seeded with the one
  resumed session (W-2), and only changed transcripts merge back.
- **H-R6, supply.** The kernel is built in CI from Containerization 0.54.0's `kernel/config-arm64`
  and published to GHCR beside its source. The agent image is built in CI from F's Dockerfile. The
  vminit is Apple's, at 0.54.0. All three are pinned (`AgentVMPins`), fetched on first use by the
  helper's `prepare`, and verified before use. Progress shows in the thread header. Until the
  workflow has run, the pins are placeholders: the VM counts as not published, and Docker stays
  the runtime. Debug builds take `FD_AGENT_IMAGE_LOCAL` and `FD_AGENT_KERNEL_LOCAL` instead.
- **H-R7, the GPL source** for the kernel is linked from the thread header while the VM's first
  download runs, and from Settings → Agents (`docs/agent-vm-kernel-source.md`). Nothing GPL is in
  the app bundle.
- **H-R8, resources.** 8 vCPUs (G: a first `rg` over this repo in 1.3 s, against 4 s with 2) and a
  2 GiB guest per turn (`AgentMicroVM.cpus`, `memoryMiB`).
- **Header.** "in a VM", "in a container" or "sandboxed" (a Mac with neither runtime installed).

## Errata: wave 2 I (a local model, 2026-11-05)

Stream I: a confined opencode planning turn reaches the user's local model (Ollama behind
Headroom) through Flight Deck's own login proxy, chat paths only (the maintainer's decision, 2026-11-05:
"Proxy chat paths only"). The code (`AgentLocalModel.swift`, `AgentStdioRelay.swift`, and the
local branches of `AgentLogin`, `AgentProxyRules`, `AgentLoginProxy`, `AgentContainer`,
`AgentMicroVM` and `AgentSandbox`) and `docs/ARCHITECTURE.md` ("Agent confinement", "A local
model") are the truth.

- **I-R1, which model.** `-m`, else the config's `model`. A model of the `opencode` provider keeps
  the Zen path exactly as before. Any other provider is read from the user's opencode config, as
  opencode 1.18.34 reads it (measured with five stand-in servers): `config.json`, `opencode.json`,
  `opencode.jsonc` in `$XDG_CONFIG_HOME/opencode` or `~/.config/opencode`, then `OPENCODE_CONFIG`,
  deep-merged. Read only.
- **I-R2, the effective base URL is `options.baseURL`.** Measured: with the key spelled
  `_baseURL` (the maintainer's config on 2026-11-05) opencode has no base URL and fails every turn
  ("undefined/chat/completions cannot be parsed as a URL"), confined or not. That provider is
  refused with a reason that names `_baseURL`. `sync-ollama-models.py` writes `baseURL`.
- **I-R3, loopback only.** `http` or `https` to `localhost`, `127.0.0.1` or `::1`, any port.
  `localhost` is 127.0.0.1, never DNS's answer. Anything else is refused, naming the URL. Only an
  `@ai-sdk/openai-compatible` provider is accepted (its chat path is the one the allow-list names).
- **I-R4, the allow-list.** Exactly `POST <base>/chat/completions` and `GET <base>/models`, no
  query string, after normalisation; the checked path goes upstream. A `POST` rule exists only in a
  local plan (nginx knows `ANY` and `GET`).
- **I-R5, no credential.** The proxy drops `Authorization`, `Proxy-Authorization`, `Cookie`,
  `Cookie2`, `X-Api-Key` and `Api-Key`, and sets none. The provider's `apiKey` and `headers` never
  reach the agent. Measured: Ollama 0.31.1 and Headroom answer `/v1/chat/completions` with no key.
- **I-R6, Docker.** OrbStack 2.2.5 carries no unix socket between the Mac and a container in
  either direction (measured), so the in-process proxy is reached through a stdio relay
  (`AgentStdioRelay`): the sidecar is `docker run -i` of the agent image's Perl as uid 1001 with
  no capability, on the turn's internal network alone, framing each connection to the runner's
  proxy. No nginx sidecar, no egress network, no `host.docker.internal`, no image change. Docker
  Desktop is not installed here; the relay does not depend on its socket sharing.
- **I-R7, sandbox.** The proxy listens on one ephemeral loopback port; the profile allows that
  port alone after its loopback deny. A provider whose base URL is not on loopback runs as before
  (direct, the sandbox's network open); one on loopback that is down refuses the turn.
- **I-R8, idle.** No separate limit: the proxy waits up to 3600 s for the model (`upstreamIdle`).
  Measured: a cold `qwen3-coder:32k` first token after 18.4 s through Headroom, warm 0.9 s.
- **I-R10, fix round 1 (review I).** H-1: the local request carries only `Content-Type`,
  `Accept`, `User-Agent` and its framing header (Headroom obeys `X-Headroom-Base-Url`). The Zen
  path keeps its headers: its client sends `x-opencode-client`, `-project`, `-request`, `-session`
  and `-session-id` (recorded with a stand-in), which its server may need. L-1 (coordinator's
  ruling): in the sandbox too, a non-`opencode/` model whose provider can't be used locally is
  refused with the reason; it never runs direct (this replaces I-R7's "runs as before"). L-2: each
  model keeps only `name`, `limit`, `modalities`, `tool_call`, `reasoning`, `attachment`,
  `temperature`, `cost`. L-3: the loopback listener serves its own `Host` alone; `Origin` and
  `Sec-Fetch-*` are refused. L-4: a chat body whose `model` isn't a configured one is a 400. M-1:
  the relay holds back unread bytes (1 MiB a stream, 8 MiB in all, a stalled stream cut at 30 s)
  and ends an open over 16 before any socket pair. A self-signed local `https` endpoint fails the
  system trust check.
- **I-R11, fix round 2 (re-review I).** The L-4 check is a streaming scanner, not
  `JSONSerialization` (which keeps the first duplicate key where Python and Go keep the last, and
  accepts a BOM, UTF-16 and trailing commas): strict UTF-8 JSON, exactly one `model` key and none
  that case-folds to it, nothing after the object, the model compared as bytes; the original bytes
  go on only after a clean scan. At most two bodies are read and checked at once per proxy
  (measured: 16 concurrent 32 MiB bodies peaked at 190 MiB resident, against 7,860 MiB before).
  After a local request the proxy drains the client (Darwin's `SHUT_RD` does not wake a relay
  writer already blocked), so one stuck stream no longer holds the relay (measured: a legit 2 MiB
  body under nine stuck streams, 37 s before, 0.0 s after). A model's `id` is kept: opencode
  1.18.34 sends it as the API name (measured), so it is the name a body may carry. In the sandbox,
  a turn with no model and no default is refused with why. The optional Zen header drops were not
  made: F's nginx can drop them only by editing `fd-proxy-init`, which is an image rebuild.
- **I-R9, failure.** A model that is down refuses the turn before it starts
  (`localModelUnavailable`), naming its URL; the turn never runs unproxied or unconfined. The
  header label is unchanged.

## Errata: visuals need no approval (2026-12-01)

The maintainer ruled: "There should never be an approval step for diagrams or visuals. They should just get made automatically." It holds for every visual kind, comps included. It replaces D11's offer and §11's suggested chip.

**What changed against D11 and §11.**
- Every job a round creates is `queued`: a round's `visualRequest` and its proposed alternates. A thread's `makeVisual` and `addAlternate` already were. Nothing writes a `suggested` job now.
- Triage no longer asks which visuals to make. The `visual-offer` question, its decoration (cost on each option), `VisualOffer.approvedKinds` and the prompt rule that told triage to ask it are gone. The round prompts still list the kinds an integrator may ask for.
- There is no "Make it": no chip, no placeholder button, no `SelectionToolbar`/`NotesRail` hook, and the app sends no `makeSuggested` command. `VisualJobStore.approve`, `approvedKinds()` and the fingerprint of `visuals/.state/approved.json` are gone.
- Failed jobs are the only way a visual stays unmade. A runner puts a failed job back up at its start, at most twice (three runs in all, each with the agent's own retries), counted in the job's optional `requeues` field so a restart does not give it more. A job a later job of the same visual replaced is not put back. It happens once per runner start, so a retry never loops inside one runner; the app's tick starts the next runner (`VisualJobStore.hasPendingWork(toStart:)`).
- Release's refusal over visuals with nothing stored names each one with its job: "`x` failed: <reason>", "`x` is still being made", or "`x` was never made" when no job asked for it. The failed block already shows "Couldn't make this visual" with the reason.

**Compatibility (§13: storage is only added to).** `VisualJob.State.suggested` and `ThreadCommand.makeSuggested` stay so old files decode. A job stored `suggested` is queued when a runner starts, in review too (the app's tick starts a runner for it), and is then made with no command; a stored `makeSuggested` queues a job still suggested and otherwise does nothing. An old `visuals/.state/approved.json` is never read. An old triage exchange holding `visual-offer` is an ordinary question and answer. `requeues` is optional, so a `jobs.json` without it decodes. No wire field or phone op existed for any of this.
