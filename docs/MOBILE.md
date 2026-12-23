# Flight Deck — the phone companion

`FlightDeckMobile` is the iOS client for the fleet the Mac replicates over `FleetKit` (see the
"Fleet replication" section of [ARCHITECTURE.md](ARCHITECTURE.md)). This doc is what only a
device on a network can prove, plus how to get a build onto one.

Flight Control (planning intakes) is on the phone: watch, steer, answer, choose a fidelity, edit rounds and start a new intake from a project header's +. The design handoff is [FLIGHT-CONTROL-MOBILE-HANDOFF.md](FLIGHT-CONTROL-MOBILE-HANDOFF.md).

**Some of it now runs.** `FlightDeckMobileTests` is an app-hosted unit suite on the simulator —
`./scripts/test-ios.sh` — and it covers the phone's decision-making: the typed-code field, the
two orderings `FleetModel` imposes on the keychain, and the status vocabulary the phone shares
with the Mac. What it cannot reach is everything below. A unit test in the app process has no
window, no camera and no second device, so SwiftUI layout, the caret, AVFoundation and the wire
itself are exactly as unrun as they were, and installing on hardware still needs a development
team and a provisioning profile this build machine does not have. Read each checklist item as
"still nobody has seen this", because that is what it means.

## Running it at all

Neither is configured in this repo, deliberately:

- **Install an iOS Simulator runtime** (Xcode → Settings → Components, or `xcodebuild
  -downloadPlatform iOS`), then `xcodebuild -project FlightDeck.xcodeproj -scheme
  FlightDeckMobile -sdk iphonesimulator build`. One is present on this build machine — which is
  why `build-ios.sh` takes its real-build branch below — but it is machine state, not something
  the repo pins, so the script is written to survive its absence. A simulator has no camera, so
  pairing by scanning is unavailable there — pairing by typing the code (checklist item 2) is
  not a fallback for this case, it is the *only* route that works on a simulator at all.
- **Or set `DEVELOPMENT_TEAM` and a bundle id you own**, then build for `-sdk iphoneos` and
  install on hardware. Neither is hard-coded into `project.yml`: this build machine has no
  provisioning profile to build against, and a real team id checked into a shared repo is a
  merge conflict waiting to happen the moment a second person's Apple ID touches it.

`./scripts/build-ios.sh` does neither of these. It builds `FleetKitiOS` for the simulator and
for a real device, and then builds `FlightDeckMobile` and its test bundle — **a real build, on this machine,
not the type-check fallback**: the script only falls back when no iOS platform is installed to
resolve a destination against, and it says which one it took (`** FlightDeckMobile BUILD
SUCCEEDED **` versus `TYPE-CHECK PASSED`; on the fallback the test bundle is skipped
entirely, because a test bundle cannot be type-checked without the host module it imports).
The difference is not cosmetic. A type-check runs no SIL passes, so Swift 6's region-based
isolation checking never fires — the first real build of this target found an error
`swiftc -typecheck` had been passing over for the life of the branch
(see `QRScannerController.metadataOutput`'s comment). Read the line the script prints rather
than assuming. See its own comments for the rest, and the note in `AGENTS.md`.

## Running the unit suite

```bash
./scripts/test-ios.sh    # 155 tests, ~40s including creating and booting the simulator
```

It creates a throwaway simulator, runs `FlightDeckMobileTests` inside `FlightDeckMobile`, and
deletes the device however it exits. It never uses a simulator you already have booted, and
that is deliberate: `xcodebuild test` INSTALLS the app onto its destination, so a run pointed
at a device someone is testing on would overwrite the build under their hands.

**What it covers**, and each of these guards a defect the phone actually shipped:

- `TypedCodeField` — that the field rewrites what is typed through `PairingCode.grouped`
  (uppercase, `XXXX-XXXX-XXXX`, `O`→`0` and `I`/`L`→`1`), that a failed checksum produces a
  verdict instead of a `PairingCode`, and that the Pair button enables on twelve symbols
  whether or not the checksum passes.
- `FleetModel` — that a keychain refusal aborts the adoption on both paths rather than leaving
  a pairing that exists only in memory, and that the four `PairingInitiator.Failure` cases map
  to four distinct messages with `.wrongCode` and `.attemptsExhausted` not swapped.
- `SessionStatusGlyph.label(for:)` — the accessibility vocabulary, string for string against
  what `SessionStatus.tooltip` produces on the Mac for the same state.
- `SessionTimelineModel` — which fetch is in flight, that a second one is refused while it is,
  that a fetch nobody answers fails on its own deadline instead of spinning forever, and that a
  late answer to a dead request changes nothing.
- `TimelineStyle` — everything the timeline decides about *what text appears at all*: that a
  tool result arriving without its call supplies the output panel rather than a command line
  (the defect the renders found), that a command line skips the bare delimiter a pretty-printed
  input opens on, that both agents' ISO-8601 spellings parse and anything else renders as
  nothing, that truncation is said with its size and only when something was cut, and that a
  VoiceOver label is capped so one row is not a quarter hour of speech.
- `JSONTree` — which tool bodies are drawn as a tree at all, and what a row of one says.
  The three gates (kind, parses whole, has structure) with a **real truncated
  `AskUserQuestion` input** proving the fallback, plus the VoiceOver vocabulary: a container's
  size and open/closed state, array positions spoken one-based, and a 300-character option
  description capped rather than read out. The parser and the flattening are `FleetKit`'s and
  run in `FlightDeckTests/JSONValueTests` on macOS — key order, number lexemes, every prefix of
  a real body refused, and the two-levels-then-stop default expansion.
- `TimelineStyle.proseLineLimit` / `.opensDetail` — **how much of a message the row shows,
  and whether tapping it leads anywhere.** One decision with three consequences, asserted as
  one: prose is drawn whole, so its row carries no chevron and offers Copy instead; a tool
  body, a thinking block, a `.prompt` and an `.unknown` keep their clamps and their way in.
  The ceiling is asserted against a **real 6,775-character answer** that runs to 201 lines in
  the row's column — cut at the ceiling, and still leading somewhere. And the invariant
  underneath both, stated once so it cannot drift: clamped and tappable are the same fact, so
  there is no whole body with a chevron and no cut body with nowhere to go. `exceeds` is
  asserted to count what *wraps* rather than what was typed, on a 2,400-character paragraph
  with no newline in it at all — the shape a real answer takes.
- `TimelineStyle.rendersMarkdown` / `.spoken` — **which parser touches which body.** Prose
  (`.assistantText`, `.userTurn`) is drawn as the Markdown it was written in; a tool call, a
  tool result and an `.unknown` never are. That boundary has a sharp edge worth stating: cmark
  reads a diff's leading `-` as a bullet, so `- removed line` comes back out of it indented and
  folded into a list with the `+` line, and `***` in a stack trace becomes a horizontal rule.
  The suite asserts a tool result is spoken **byte-identical** for that reason. It also asserts
  the flattening the VoiceOver label now does — a raw body announced `**Fixed**` with its
  asterisks, and a listener cannot skim past those.
- `SessionTimelineScreen` — the decisions the session screen makes that are not layout:
  *where* a failure is said (at the top, with the conversation still under it — the bottom of a
  list is where nobody is looking fifteen seconds after a re-read of the live edge times out),
  where a failed *prefetch* is said instead (also at the top, but never through `phase`, so a
  background read cannot take the conversation off the screen), that an empty
  state never appears while a fetch is running, that a codex session never claims a number of
  sub-agents, that a tool call is paired with its output by `callID` rather than by position,
  that folding a result into its call never swallows a result whose call is off the page and
  never swallows prose, and *when* an arriving page scrolls the list — always on the first one,
  never over a reader who has scrolled up.
- `PromptComposer` — the composer's two decisions, which are the only parts of a SwiftUI view a
  test in this process can reach: **whether this tab can take a message at all**, and whether
  this draft can be sent. The first has three refusals with their exact copy (codex and any
  agent this build has never heard of; a `"shell"` tab *and* a statusless one, which are
  different values and not the same check; a session the fleet no longer lists) and three
  negative controls — `idle`, `busy` and `waiting` are all **available**, because a prompt
  arriving mid-turn is the ordinary case and the Mac queues it. The second is the Send button's
  rule: refused for whitespace, refused for text the Mac's own `PromptText` would refuse, and
  refused while an earlier message is still in flight, which is the double-tap guard that stops
  one tap becoming two messages in an agent's queue.
- `PromptCard` and `SessionTimelineModel.blocked` — **which question the phone thinks is open,
  and which controls it draws for it.** What a session is blocked on is *derived* from the feed
  by the same rule the Mac runs — the newest tool call with no result, while `waiting` — never
  fetched and never cached, so the suite can pin it as a pure function: the call the card names
  changes on its own when the Mac raises the next dialog, which is the stale-tap race in
  checklist item 47 asserted from the phone's side. It also pins what the card refuses to
  offer: a multi-select question gets a sentence and no buttons at all, a refusal is shown in
  the Mac's **own** words rather than as a generic failure, and an answer nobody confirms
  becomes a failure on its own deadline whose copy does not invite a retry — the same discipline
  as the composer's, and for the same reason, since a blind retry here presses Return twice on a
  permission dialog. What it cannot reach is whether a tap moves a real terminal — that is items
  42-47.

**What it structurally cannot cover.** Every one of these is on a checklist below instead, and
none of them should ever grow an assertion here that merely re-reads the source:

- Anything SwiftUI renders or measures — layout, wrapping, the disabled button's *appearance*,
  where the caret lands when `text` is reassigned mid-string. There is no window in a unit-test
  process and no UI-test target on this side.
- Whether a modifier does anything at runtime. `.textInputAutocapitalization(.characters)` is
  a hint to the software keyboard; a unit test can only observe that the source contains it,
  which is not a test.
- The camera. A simulator has none, so `QRScannerController` — the least-proven code on this
  branch — is unreachable from here in full.
- The wire. Pairing and replication need a second process on a real network; see "The
  cross-process check" at the end.

## The manual checklist

Each item is stated as an observable outcome, not "check it looks right". None of these are
run by anything on this machine.

1. Pair by scanning; the Mac's Devices tab shows the phone as Connected.
2. Pair by typing the twelve-character code instead of scanning; same outcome. This is not a
   lesser path — it is what a user falls back to when they decline the camera, and it is the
   only pairing route that works at all on a simulator.
3. Rename a session on the Mac — the phone's row changes within a second.
4. Let a session finish while looking elsewhere — the unread dot appears on both.
5. Tap the row on the phone — the dot clears on the Mac. Unread is one fleet-wide fact (spec
   §8), not a per-device one.
6. Close a project on the Mac — its section leaves the phone.
7. Put the phone on cellular, then back on Wi-Fi — it reconnects without re-pairing.
8. Quit Flight Deck — the phone shows "Not connected", dimmed, not a frozen live-looking fleet.
9. Leave the phone off the network for ten minutes, then return — it resumes rather than
   re-downloading (check the Mac's log for a replay rather than a snapshot).
   Force-quit and relaunch the app as well. The list should appear at once with "Connecting…
   showing what it said …", and the Mac's log should show `resume … mode=replay`. Open a
   session you read before: its conversation should be on screen before any spinner. Quit and
   relaunch Flight Deck on the Mac, then relaunch the phone: the log should now show
   `snapshot-seqTooOld` (the epoch changed), not a replay.
10. Revoke the device on the Mac — the phone disconnects and cannot reconnect.
11. Let a pairing code expire unscanned, then scan it — it is refused.
12. Arm a code, quit Flight Deck before it is scanned, relaunch, then wait out the window and
    scan it — it is refused. Item 11 never restarts the app, so it cannot exercise this: a
    provisional pairing row that outlives the process it was armed in must be revoked at the
    next launch, not merely re-timed against a clock that reset when the app relaunched.
13. **Type a code with one character wrong.** The phone says "That code doesn't look right"
    *without* contacting the Mac — and the Mac's next three attempts are still available, so
    the correct code entered immediately afterwards pairs. A checksum that had stopped working
    would show up here as a generic pairing failure and a spent attempt.
14. **Type a wrong-but-well-formed code three times, then the correct one.** The third failure
    burns the window: the Mac's sheet closes, and the correct code afterwards is refused. Arm
    again and it works.
15. **Arm two Macs at once and type the second one's code into the phone.** It pairs with the
    second. Then, on the *first* Mac, enter its own correct code — it still has all three
    attempts minus the one the phone spent on it. The budget is per-Mac (spec §7); a global
    counter would have left the first Mac short.

16. **Tap any session row — it opens.** Every row, read or unread, connected or not. This is
    the item that came back three times as "tapping sessions does nothing", and it was true:
    until Task 4 the row was a `Button` only when it was unread and there was nothing to open.
17. **Tap an unread row and watch both things happen**: the screen pushes *and* the dot clears
    on the Mac. One gesture, two effects — the mark rides the same tap (spec §8), and a
    `simultaneousGesture` on a `NavigationLink` is the only untested part of that pairing.
18. **Scroll steadily up through a long conversation and never wait.** There is no "Load
    earlier" and there must not be one: history is read a page before the reader reaches it, in
    runs of `SessionTimelineModel.prefetchPages`, so rows are already in place when they arrive.
    Watch two things while scrolling. First, that pages landing above the reader do not move
    what they are reading: a `List` does not see to that itself, `ScrollbackAnchor` does, at the
    top of the list, mid-fling and part-way down (`ScrollbackPagingTests`). Second, that the
    spinner at the top appears rarely or never — it is the miss case, not the normal one, and a
    reader who sees it on every page is watching the runway fail to keep up. A fling that does
    hit the top gets a few pages above it, the last after a short pause, and stops there. **Holding a finger down at the top
    is the exception, on purpose**: pages stream in under it for as long as it is held, and stop
    when it lifts (`ScrollbackUITests`). Keep going to the top of the transcript: the spinner
    goes away for good rather than re-fetching the first page forever, and nothing is left above
    the oldest row.
19. **Open a session, go back, and open it again.** The conversation is still there, and no
    fetch runs for what the phone already holds — the model is cached per session, so this is
    where a rebuilt-on-every-update model would show up as a screen that empties itself.
20. **Quit Flight Deck on the Mac with a session screen open, then scroll up into history.**
    The reason appears at the TOP of the list, where the missing history would have been, with
    the conversation still under it — never a blank screen, never a message at the bottom where
    the reader is not, and never `phase`'s full-screen failure, because a read nobody asked for
    must not take the conversation away. Then scroll again without reconnecting: it retries on
    the gesture, so there is nothing to tap and nothing that stays stuck.
21. **Rename a session on the Mac while its screen is open** — the title in the navigation bar
    changes. The session is read live out of the fleet rather than captured when the screen was
    pushed.
22. **Open a session and check where it lands.** On the NEWEST message, not the oldest one of
    the most recent page. A `List` draws oldest-first, so this is a programmatic scroll
    (`SessionTimelineScreen.follow`) and the only part of it a test can reach is the rule about
    *whether* to scroll — that the scroll itself happens is this item. It must not visibly
    animate from the top.
23. **Open a session, scroll up into the history, and let the agent keep working.** New rows
    land below without moving what is being read. Then scroll back to the bottom: from there
    on, arriving rows are followed. This is the one behaviour the 1.5s poll can ruin, and it
    ruins it continuously rather than once.
24. **Give an open session a multi-step task on the Mac** — new rows land on the phone
    throughout the turn, not all at once at the end. Item 3 does not cover this: a rename fires
    an event and a long busy turn fires none, which is exactly the case the poll exists for.
25. **Leave the session screen** — the Mac's log shows the timeline requests stop. An idle
    session's screen never issues one at all.
26. **Tap a `Bash` row.** The full command and its full output, each with a working Copy button,
    and the text is selectable as well. Then tap a row for a tool result whose call is NOT on
    screen (page back until one is orphaned): it must show the OUTPUT, not the first line of it.
27. **Open a **codex** session and a **claude** session side by side while both are working.**
    Claude's footer may read "Working — 2 subagents"; codex's says only "Working", **never
    "0 subagents"** — codex writes no sub-agent record of any kind, so its count of 0 means
    unknown, not none.
28. **Neither agent shows a cursor, a caret, or a typing animation, at any point.** Both are
    read from files that carry whole records, so a live cursor would be a fiction.
29. **Look at a long conversation at the largest accessibility text size.** Rows grow; the
    symbol column, the timestamp and the tool cards do not collide or clip. Rendered offscreen
    at `.accessibilityExtraExtraExtraLarge` and it holds, but a render is not a device.
30. **Tap an `AskUserQuestion` row and open its options.** The input opens as a TREE, two levels
    deep, with `options: [3]` collapsed; tapping that row opens the three options and tapping
    an option opens its `label`, `description` and `preview`. Then tap **Raw** — the same
    ninety lines of pretty-printed JSON that were there before, and **Copy** puts that text on
    the clipboard in either mode. Go back and open the row again: it is on the tree, because
    the mode is per-screen and is deliberately not remembered.
31. **Tap a tool call whose input the Mac CUT** (a `Bash` heredoc past 64 KB is the one shape
    observed doing it). There must be **no tree toggle at all**, the monospaced text must be
    there, and the scissors notice must still say both byte counts. A parse error where the
    content should be, or a tree drawn from a fragment, is the failure this whole path is
    shaped around. Rendered offscreen (`.superpowers/sdd/ui-renders/json/truncated-*.png`) and
    it holds; nobody has tapped it.
32. **Look at a tree with a very long string value at the largest accessibility text size.** A
    300-character `description` wraps under its key rather than clipping, and the indent — which
    is capped at five levels — has not eaten the column.

Items 33-38 are the composer, and they matter more than their position at the bottom of this
list suggests: **nobody can automate a real tap**, and this is the one feature on the phone
that ends with text going into a live terminal. Everything a test could settle about it is
settled (see `PromptComposer` under "Running the unit suite") and every one of these is
something a person passes or fails by *watching the Mac*, not by watching the phone.

33. **Type a message on the phone with the Mac's session idle.** It appears in the terminal's
    input box and submits, and the outbox row above the field disappears once the message
    comes back in the transcript. Nothing on the phone claims it landed before then — while it
    is in flight the row says "Sending…", and after the ack it says "Waiting for your Mac to
    type this", which is all an `ack` entitles anyone to say.
34. **Type a message while the session is mid-turn.** The row says "Waiting for your Mac to
    type this" and stays there; when the turn ends the text is typed and the row goes. This
    is the ordinary case, not the edge one — it is when a person reaches for their phone — and
    a composer that greyed itself out for the length of a turn would be a feature that stops
    working exactly when it is wanted. The field must stay live throughout.
35. **Type into the Mac's input box, leave the draft there, then send from the phone.** The
    draft is killed, the phone's message is submitted, and the draft is yanked back —
    unsubmitted, and character for character what it was. Nothing the user half-wrote is sent,
    and nothing is lost. This is the item that protects work nobody else can see.
36. **Open a codex session on the phone.** There is no field at all, and the line under the
    conversation says Flight Deck can only type into a Claude session from here. Nothing is
    typed into the codex TUI — **verify by watching the codex tab, not by trusting the phone**.
    Its tab holds the thread's writer lock, and the terminal route has no input box that can be
    found safely: `InputBar.read` locks onto a line beginning `❯`, which a plain shell draws
    too. Do the same for a tab sitting at a shell prompt: same absence, different sentence.
37. **Send from the phone, then quit Flight Deck before the ack.** Within fifteen seconds the
    row turns orange and says the Mac didn't confirm it. It does **not** retry — a timeout
    cannot tell "never arrived" from "arrived and the ack was lost", and a silent retry is how
    a message gets typed twice — and tapping Dismiss removes the row without sending anything.
38. **Tap Send twice as fast as you can, on a slow link.** One message reaches the agent, not
    two. The button is disabled from the first tap until the first ack lands, which is the only
    thing standing between an impatient thumb and a duplicated instruction.

39. **Open a session and read an answer without leaving it.** A `Claude` row draws the whole
    message — headings, lists, fenced code — and has **no chevron**. The tool cards above and
    below it still do. This is the item the whole change exists for, and the failure it guards
    is the one the user reported: an answer clamped to a few lines with a drill-down onto the
    same words.
40. **Long-press an answer.** A word is selected where you pressed, with handles, and nothing
    lifts out of the list. The edit menu has Copy, Reply and **Copy Message**, and Copy Message
    puts the whole message on the clipboard — the one capability the drill-down was still
    carrying, which a row-wide context menu used to hold before every block became selectable.
41. **Find an answer long enough to hit the ceiling** (120 lines in the row's column — a long
    architecture write-up does it; a pasted file in your own turn certainly does). It stops
    **mid-line**, with "Read the whole message" under the cut, and tapping the row opens the
    whole thing. A cut with no line under it, or a line under a message that was *not* cut, are
    the two ways this can be wrong.

Items 42-50 are **answering a question from the phone** — the phone tapping Allow, Deny or an
option on a dialog the agent is blocked on. Three things there are covered by no automated test
and cannot be, and these items are the only cover any of them has. **A key event reaching
`Ghostty.SurfaceView` never runs under XCTest**: a one-off in-process probe drove a real claude
terminal and watched the marker move under `sendArrowDown`/`sendArrowUp`/`sendEscape`, and
nothing re-proves it since. **`.allow` landing on the dialog's first row is a convention read
off captures**, not a guarantee — six screens of claude 2.1.241 taken on one day, and the two
people who wrote the arm and the card each flagged it as unverifiable from their side. **And
the status-file/transcript write race is timing no fake reproduces.** Run these in order: 42 is
one Escape with no screen inference behind it, which makes it the fastest diagnosis on this
page.

42. **Deny first, on a permission prompt.** Get a claude tab to a Bash permission dialog
    (`--permission-mode manual` is required — 2.1.241 defaults to `auto` and a classifier
    approves an `ls` with no dialog at all). From the phone, tap **Deny**. The terminal must
    dismiss the dialog, and the transcript must close the call `is_error=True "The user doesn't
    want to proceed with this tool use"` — Escape is a real denial, not merely a dismissal, and
    that is what makes Deny the safe half. This item is first because it is one `sendEscape()`
    with no screen read, no arrow and no confirmation behind it: **if anything in this feature
    works it is this, and if it does not, `sendEscape` is not reaching the pty and nothing
    below will work either.** Do not go on to 43 until this passes.
43. **Allow, and watch which row the selection lands on.** Same dialog, and — this matters —
    **first press ↓ at the Mac's own keyboard so the cursor is NOT on row 0**, then tap
    **Allow** on the phone. The marker must move back UP to the first option ("Yes") and
    submit; it must never land on a "Yes, and don't ask again…" row. **This is where the
    automated suite is thinnest, and it is thin in a specific way.**
    `AnswerPromptTests.testNoAnswerCanReachTheDontAskAgainRow` — the assertion whose name says
    "security" — does **not** catch a driver that presses Return blind, because its fixture
    already starts on row 0, so a blind Return happens to be right. The test that catches a
    blind Return is a different one, `testAllowMovesToTheFirstRowAndReturns`, whose fixture
    starts on row 2.
    **Since 2026-08-24 one of them does stand on a real surface.**
    `testAllowOnACapturedClaudeDialogWillNotReturnUntilTheMarkerMoves` runs the `.allow` path
    against `permission-write-row2.captured.txt`, a real 2.1.241 Write dialog captured after
    two Down keystrokes, and asserts no Return goes out while the marker is still on the
    accept-edits row. That is the security property, on a screen claude actually drew.
    **What this item still adds, and it is not nothing: a screen that REPAINTS.** A capture is
    a still image, so the automated test can only prove the driver refuses to press Return
    when the marker has not moved. It cannot prove the happy path — arrows sent, claude
    repaints, marker is genuinely on row 0, Return lands there. Only a live dialog can, which
    is why moving the cursor by hand first is still the point of this item. If the selection lands
    anywhere but the first row, **stop**:
    `SessionStore.answerPrompt`'s `.allow` arm and the captured dialogs disagree about the
    dialog's ordering, and the fix is a fresh capture and a rewritten arm, never an edited
    fixture.
44. **The card appears and goes away on its own.** Open a session on the phone. On the Mac, get
    it to a permission prompt: the card must appear above the composer within a second or two
    **without touching the phone**. Now answer it *in the terminal*: the card must go away,
    again untouched. Both directions ride the `activityChanged` event and the fetch it
    triggers; if either fails, the `.onChange(of: session?.activity)` in
    `SessionTimelineScreen` is the first place to look, and nothing under `test-ios.sh` covers
    it — deleting that modifier fails no test.
45. **An `AskUserQuestion`, answered from the phone.** Ask claude to ask you something with
    three options. The card must show the question, its header, and each option with its
    description. Tap the **third**: it ticks, and nothing is sent. Tap **Send answer**. The
    terminal's selection must move down twice and submit, and the transcript must record the
    third option's own label — not the first, and not a row the Mac has no label for.
46. **The simple race.** Get a dialog up, let the phone draw it, answer it *in the terminal*,
    then pick and send on the phone before it refreshes. The phone must say **"Your Mac has moved on from
    this."** and the terminal must not move a row.
47. **The hard race, and it is the most important item on this list.** Answer a permission
    prompt at the Mac's keyboard and let claude raise the next one **immediately**, so the
    session never leaves `waiting`. Nothing changes activity, so no event fires, no fetch runs,
    and nothing tears the phone's card down — it is still drawing prompt 1 while prompt 2 is on
    screen. Now tap that stale card. It must be refused ("Your Mac has moved on from this."),
    and **the second dialog must not be answered**: watch the terminal, not the phone. This is
    the case a cache of "what I last served" would have got wrong — the served entry would
    still be prompt 1 and would still match — and re-derivation from the transcript gets right,
    because prompt 2 has a different `tool_use_id`. If it ever fails, the answer is not a
    fresher cache; it is that something started caching.
48. **The write race, and how to tell a retry from a loop.** Watch the moment a session goes
    `waiting`. claude writes the status file and the transcript by independent paths, so a
    fetch can beat the record to disk. If the card appears blank or shows the *previous* call
    for a beat and then corrects itself, that is the single deferred retry in
    `SessionTimelineScreen` (900ms) doing its job — it has been reasoned about and **never
    observed against a real race**, so this item is the first time anyone sees it. If it stays
    wrong, add a **second** retry at a longer delay. Do not turn it into a loop: a `waiting`
    session can sit for an hour, and the distinction is that a retry stops whether or not it
    succeeded, while a loop spends a battery re-reading a file that changes when a human moves.
49. **A multi-select question.** Ask claude something with `multiSelect: true`. The card must
    show the question and its options with **no buttons at all**, plus the sentence "This
    question takes more than one answer. Answer it on your Mac." A control the card cannot
    honour is worse than no control, so it draws none. Note while you are there that a question
    card never has a Deny button either, answerable or not — an option is the only thing the
    phone can say to a question, and dismissing one is done at the Mac.
50. **A historical question reads as one, and it reads twice.** Scroll back to an answered
    `AskUserQuestion`. It must render as the question and a bulleted list of its options, not
    as a JSON tree. Then look at a *live* one: the same question is on screen **twice** — once
    as the history row, once as the card above the composer. That is inherent to deriving the
    card from the feed rather than transmitting it, and the row is what makes an answered
    question readable at all. Nobody has decided whether it reads as duplication or as context;
    this item is where that gets decided, by looking.
51. **Highlight a sentence in an answer, and read the menu.** Copy and **Reply**, with Reply
    at the end of the bar. Everything about this is unreachable from a test in this process:
    `TimelineSegmentTests` pins where a body is split and `TimelineReplyTests` pins what lands
    in the box, and neither can raise an edit menu. Check it on the reader's own turns too —
    both kinds of prose are selectable, deliberately.
52. **Drag a selection past the end of a message.** It stops at the message's edge, because
    each prose run is its own text view. This is the one place the design is visibly narrower
    than a web page, and the item exists so somebody decides by looking whether that reads as
    a limit or as nothing at all.
53. **Start a drag on prose and scroll the conversation.** The classic failure of a text view
    inside a `List`: the text view eats the pan and the list stops moving. It should scroll.
    Then long-press a fenced code block, a list, a quote, a table cell, a tool card and a
    command's output: each selects text in place with handles, and none lifts into a context
    menu. Tap a tool card with nothing selected: its detail screen still opens.
54. **Reply with something already in the box.** The quotation appends under what is there,
    two newlines below it, and the keyboard comes up with the caret in the space it made. A
    second Reply stacks rather than replacing. Then send it and watch the field clear —
    including the deferred second clear, which is a real repaint bug and not superstition.
55. **Compare a long answer against the Mac.** Prose is drawn by a second renderer now
    (`TimelineProseText`, `TimelineMarkdown.theme` as attributes), and the two were compared
    offscreen at 370pt in both themes — they matched line for line, 250pt against 246.3. What
    that comparison could not cover is Dynamic Type: run the text size up to
    `.accessibilityExtraExtraExtraLarge` and check headings still grow with the paragraphs.
56. **Find a message past the ceiling and read the More link.** An unadorned accent word on
    its own line, in the prose's left margin — no chevron. Tap it, then find Less in the same
    place relative to the text. Then find a message that *ends* on a long code block: it draws
    the block whole and offers **no** More at all, which is the case the clamp reports rather
    than infers.
57. **Open the `+` menu with two logins for one agent.** One row per agent in the sidebar's
    order, a submenu where an agent has more than one account, a tick on the default — and the
    tick only inside a submenu. Sign an account in on the Mac, background the phone, come back
    and open it again: the new account is there. That last step is the only way the menu is
    ever refreshed, since preferences emit no fleet events and there is nothing to push.
58. **Point the phone at a Mac that predates the menu.** The `+` still offers one "New
    session" row and still works. Then sign every account out on a current Mac: that project's
    `+` greys out instead, because an empty answer and no answer mean different things.

59. **Mark a session read on the phone, then unread again from the row's menu.** Open a session
    so its dot clears on the Mac, come back, press and hold the row, and choose "Mark as
    Unread". The dot returns **on the Mac as well** — unread is one fleet-wide fact (spec §8),
    and this is the half that proves it is not a one-way door: before this item existed, a
    session the phone had opened could not be flagged to come back to from the phone at all.
    Nothing changes until the Mac echoes it, so watch for the dot arriving rather than blinking.
60. **Close a session from the row's menu, and from the swipe lane, and note that only one of
    them asks.** The menu's "Close Session" opens a confirmation naming that session; the swipe
    lane's Close still closes on its second tap with no prompt. That asymmetry is deliberate —
    the swipe spends two gestures getting there, a menu item spends one — so read it as intended
    rather than as an inconsistency to tidy up. Cancel the dialog and confirm nothing closed.
    Then confirm it, and check the Mac's **Reopen Closed Session** brings the tab back *on the
    same conversation*, which is what the dialog's message promises.

61. **Put the Mac on Wi-Fi with Tailscale up, put the phone on cellular with Wi-Fi OFF, and scan
    the QR.** The Mac's pairing modal dismisses and the phone's fleet list populates. This is the
    scenario that produced the defect the ranked endpoint list and the two-endpoint pairing code
    exist to fix (see [NETWORKING.md](NETWORKING.md), "Discovery and reconnection") — a phone
    that never leaves the LAN cannot exercise it, so no single machine can automate this one.
62. **Let the Mac's screensaver come on with the phone app open in front of you.** The
    reported failure: the connection stops working and only a force-quit brings it back. What
    should happen now is that the phone's TCP keepalive notices within about twenty-five
    seconds and the connector retries on its own — the fleet list goes stale, says it is
    reconnecting, and comes back. Nothing about this is reachable from a test: it needs a real
    screensaver, a real Wi-Fi interface and a peer that stops answering without saying so.
63. **Background the phone app for a few minutes, then come back to it.** It must
    reconnect without being force-quit. This is the path that never once worked — the redial
    was keyed on `.background → .active`, and iOS returns through `.inactive`, so the
    predicate was false every time. Verified against a simulator and the live Mac by watching
    the source port change on return; verify it on the handset, where the socket is genuinely
    destroyed rather than merely idle.
64. **Leave the phone connected and idle for an hour, untouched.** The keepalive
    probes every ten seconds of idleness, which is brisk for a LAN and is meant to be. What
    this item is looking for is the opposite failure from the one above: a connection that
    keeps *dropping* and redialling because something on the path objects to the probes, or a
    measurable battery cost from a socket that never goes quiet.

65. **Open a session full of task notifications and read one.** A session that ran subagents
    is the fixture — `Schedule`'s has 45. Not one `<` may be visible in any row. Each reads as
    a summary sentence with its outcome at the trailing edge of the heading row, a short table
    of `task` / `call` / `output` / `usage` underneath, and then the agent's own report as
    markdown. `usage` in particular must read "65,202 tokens · 36 tools · 3m 53s" and never the
    `<subagent_tokens>` tags it arrives as — that field is the one whose value is itself markup,
    so it is the one that regresses first.
66. **Tap that row, then use the Copy button, then read it with VoiceOver.** All three surfaces
    were fixed after the row was, and each is a separate way for the markup to come back. The
    detail screen shows the same structure with the outcome in ITS header and the report whole
    (and a fenced block inside that report must have a visible edge, not vanish into the grey
    panel). Copy puts readable text on the clipboard, never tags. VoiceOver announces the
    summary, the outcome, and then **the report** — if you hear a task id and a `/private/tmp/`
    path and then nothing, the 240-character clip is eating the thing you were listening for.
67. **Find a `!` command whose output happens to start with a tag** — `!cat` any HTML or XML
    file — and confirm it renders as output, whole. It arrives under `bash-stdout` but as the
    same `.systemNotice` kind as a notification, and a body like `<html>…</html>` parses as a
    perfectly good run of fields. If it is mistaken for a notification the row collapses the
    whole file to a single line and the content is gone from the row, the clipboard and
    VoiceOver at once.
67a. **Send this session a message from another Claude session**, once while it is idle and
    once mid-turn. Each arrives as its own row headed by the SENDER's session name (never
    "You", never "Cross session message"), with a speech-bubble glyph, its numbered lists and
    code spans rendered as markdown, and no `<cross-session-message>` tag anywhere. The idle
    one is the regression: before, the phone dropped it entirely and showed the agent
    answering nobody. Then send one with `flightdeck peer send` to a Claude tab that has a
    relay, and one to a codex tab. The relayed one is headed by its WRITER, not by the
    receiving tab's own name. The codex one is a message row, not a `ReceiveMessages` tool
    card. Neither shows a socket path, a `<\cross-session-message` tag, a `[Peer transport: …]`
    note or a `[Relayed by Flight Deck: …]` note.
67a′. **Reply from the receiving session** with `SendMessage` and with
    `flightdeck peer send "<name>" '…'`, once to the name and once to the `uds:` address the
    message came from. Each reply is a prose row headed "To <name>" with an up-right arrow
    glyph, not a JSON tree or a terminal card; a received message is headed "From <name>" with
    a down-left arrow. The reply to the socket is named too, after the message that came from
    it; so is a send to a tab id, after the fleet's tab. Only an address nothing names reads
    "To another session". A send to a name nobody has carries the Error chip.
67a″. **Peer messages arrive collapsed.** A message, received or sent, longer than three lines
    shows its first three, slightly dimmed, with a chevron at the left of its header and no More
    link. Tapping the chevron or anywhere on the header line opens it in place at full
    opacity, and the chevron turns down; tapping again closes it. A message of three lines or
    fewer is drawn whole, undimmed, with no chevron. The agent's own prose is never collapsed.
67b. **Paste text into a prompt on the Mac** (enough that Claude Code wraps it as a paste) and
    check the phone's "You" row: the pasted text reads inline with what you typed around it,
    and no `<pasted_content id="…">` or `</pasted_content …>` tag shows. Paste one that itself
    contains a `<system-reminder>` or a peer message: it must stay inside your row as you
    pasted it, not split into a notice.

67c. **A background subagent hits a Bash permission dialog.** The session's Subagents section
    lists its agents. The blocked agent's status dot is orange, and its parent rows (if it is
    nested) are expanded so it is visible; a blocked top-level agent has no parent to expand.
    The session's caption reads "Waiting for you — <type>: permission prompt", and the card reads
    "From <type> — <description>". Allow from the phone resolves the dialog on the Mac and the
    card goes. Tap a parent row: it collapses, and stays collapsed until another agent blocks.
    A session whose subagents are all done shows them until the next prompt, then drops them.

68. **Answer a two-question prompt from the phone.** Ask claude something with two questions
    in one `AskUserQuestion`. The card shows BOTH, each with its options; tapping records a
    choice rather than sending one, and "Send answers" stays disabled until every question has
    one. Send it, then watch the Mac: the terminal walks question one, question two, and the
    review screen, and lands on the answers you picked. This is the item the whole feature
    exists for — 16% of real questions have more than one.
69. **Answer a checkbox question from the phone.** Ask for one with `multiSelect: true`. Tick
    several boxes, send, and watch the Mac tick exactly those and press the row underneath.
    Then do it as the FIRST of two questions: that row reads "Next" there and "Submit" when the
    question is alone, and pressing the wrong one either commits early or fails to commit.
    **Then answer in your own words.** Every question card has a "Type something" field under
    its options. On a lone single-select question, type a word and tap **Send answer**; the
    terminal must show your words on its row and then commit them. On a checkbox question,
    tick one box and type in the field; its tick appears. Send, and the Mac must tick the box,
    paste your words (its row ticks with no Return), then press Submit and the review. Check
    that the keyboard does not hide the field. The suites cannot see the keyboard, so this
    check is manual.
    **Then dismiss one.** Every question and permission card has an × in its top-right
    corner. Tap it on a question: the terminal's dialog must close, as with Escape at the Mac,
    and the card must leave. Tap it on a permission prompt: it must deny, exactly as Deny does.
    **Then minimize one.** A question card hides the message box while it is expanded. Tap the
    chevron in its top-left corner: the card shrinks to its title line, the × stays at the right,
    and the message box comes back. Tap it again: the question returns and the box goes.
70. **Interfere while it drives.** Send a set, and while the Mac is walking the dialog, move
    the cursor in the terminal yourself. The drive must STOP — no further keys — rather than
    counting arrows from where you left it. Nothing is committed until the review is submitted,
    so the dialog should be left answerable by hand.
71. **Kill a session mid-turn with an API failure (or seed `apiError` in `sessions.json` and
    relaunch)** — a red `exclamationmark.triangle.fill` appears at the LEADING edge of that row
    on both devices, VoiceOver reads "Stopped — API error 529 (overloaded)" identically on
    both, and it survives with `activity == nil`. Do this with **"Retry after API errors" off**
    (Settings → Shell & Environment → Recovery, which is also the default), or that string is not what you
    will hear: an armed retry appends its own clause and the label becomes "Stopped — API error
    529 (overloaded) · retrying, attempt 2". Both devices build it from the same
    `SessionAPIError.label`, so they still have to agree — it is the expected text that moves,
    not the identity.
72. **Send from the phone mid-turn, then background the app or navigate back to the fleet
    list before the turn ends.** Return once it has — the outbox row is gone on its own, with
    no reopen needed to force it. This is `chaseDelivery`'s reason to exist, beside items 33-38's
    composer: every other trigger that could retire a delivered ghost — an activity/dialog
    change, the busy-poll, the reconnect refresh — is scoped to the screen being on top, so
    before this fix a reader who looked away mid-turn could come back to "Queued to your
    agent" that nothing but leaving and re-entering the session would clear.
73. **Arm a retry and watch the session screen.** Turn **"Retry after API errors"** on (Settings → Shell &
    Environment → Recovery), give a session a transient API failure, and open it on the phone.
    An orange `arrow.clockwise` strip appears above the timeline reading "Retrying — attempt 1,
    next in 28s", and the seconds must tick DOWN once a second without the list beneath
    flickering or losing its scroll position — the `TimelineView` is deliberately wrapped around
    the strip alone, and a jumping list is the symptom of it having been hoisted. Let it reach
    zero: the text becomes "any moment now" and stays readable rather than counting into
    negatives. Then check the three shapes the unit suite structurally cannot reach, because it
    only covers the pure `retryBannerText`:
    - **Stacked.** Have the same session raise a plan gate while the retry is armed. Both strips
      show, the plan gate ABOVE the retry strip, edges flush and no gap between them — they are
      two children of one `VStack(spacing: 0)` in the top inset.
    - **Neither.** Open an ordinary session with no gate and no retry. The timeline must start
      hard against the navigation bar. That `VStack` is now always present where an `if let`
      used to be, so a stray `Spacer`, padding or minimum height in it shows up here as a band
      of dead space at the top of every session on the phone.
    - **Gone.** Let the retry succeed, or interrupt the agent's turn on the Mac. The strip
      disappears on its own, with no reopen needed.
74. **Drag the keyboard away through the conversation, slowly.** Tap the composer, then drag
    down through the list. The field must stay glued to the keyboard's top edge the whole way,
    Messages-style — not sit still above a widening gap and snap down when the finger lifts,
    which is what SwiftUI's own keyboard avoidance did (its keyboard safe area only moves on
    show/hide notifications, and a drag posts none until it ends). Then the shapes around it:
    - **Smooth at both speeds.** Drag slowly, then flick fast. The field must move without
      judder either way. Jerkiness here means a per-frame value is reaching LAYOUT again —
      `KeyboardLiftedInset` pads only by the settled overlap and offsets by the live one;
      padding by the drag re-lays the whole `List` out under your finger on every frame.
    - **Release halfway.** The keyboard springs back up and the field rides it, no gap and no
      jump when it lands.
    - **Tap to raise.** Tap the field with the keyboard down: it slides up with the keyboard,
      no jump at either end. A field left UNDER the keyboard means the probe is not tracking —
      it must be pinned to the root view controller's view's `keyboardLayoutGuide`, not the
      window's, which on iOS 18.3.1 never moves.
    - With the keyboard up the last message is not hidden behind the composer, and a blocked
      `PromptCard` rides above the field throughout.
    - **Height change with the keyboard up.** Switch to the emoji keyboard and back, and toggle
      the predictive bar. The field follows each height change with the keyboard, no gap and
      no overlap once it settles.
    - **Push and pop with the keyboard up.** With the field focused, open a detail row, come
      back. The field and the last message sit where the keyboard now is — no blank gap under
      the conversation. A gap means the hide notification that landed while the timeline was
      off screen was not made up for by the probe's first settled report on re-entry.
    - **iPad: floating keyboard, and a hardware keyboard.** Pinch the keyboard to float it,
      then undock/split it: the field drops to the bottom and stays there, never thrown up the
      screen. With a hardware keyboard attached, only the shortcut bar shows — the field sits
      just above it. A field flung upward means an undocked end frame was counted as a docked
      keyboard (`KeyboardOverlapReader.overlap(keyboardEnd:windowBounds:safeBottom:)`).

    A snap at the end of a drag means the probe in `KeyboardOverlapReader` is not being laid
    out on every frame of it. The fallback, if it ever is not, is a `CADisplayLink` sampling
    the root view's `keyboardLayoutGuide.layoutFrame` for as long as the drag lasts, in that
    same file.
75. **Watch a Flight Control run from the phone.** Start a Full plan on the Mac for a project
    with Flight Control enabled. On the phone the intake sits at the TOP of that project's
    section with a blue pill "REFINE N" (or DRAFT) and a clock that counts up once a second.
    Open it: the strip shows REFINE N OF M, the clock matches the Mac's IN THE AIR within a
    second or two, and the tape's dots match the Mac's board slot for slot. Wrong: a clock
    that jumps backwards when the screen refreshes, a negative clock, or a dot count that
    differs from the Mac's board.
76. **Get the banner once, and only once.** Leave the phone on the Sessions list. On the Mac,
    let triage reach Needs answers. The banner drops in within about two seconds, reads
    "<title> needs answers", and a tap opens the intake. Background the phone, come back: no
    second banner. Force-quit and relaunch the phone app: no banner (the badge "1 needs you"
    is there instead). Wrong: a banner on relaunch, or none at all while the list is open.
77. **Pull the network during a run.** With an intake open, turn on Airplane Mode. The screen
    dims, the clocks STOP and show the no-signal mark; they do not keep counting. Turn it off:
    the clocks resume at the Mac's true value, without counting backwards.
78. **Read the plan and its changes.** From the intake open Plan: sections are listed with
    churn bars; a section the Mac's convergence flags is amber. Open a section: the reader
    lands on it. Tap Changes: blocks the last round added are tinted green and removed ones
    struck through. A note left on the Mac shows as a yellow wash on its passage; tap it to
    read it. Wrong: a note on the wrong paragraph, or a note that is on the Mac but nowhere on
    the phone (it should at worst be under "Notes not pinned to a passage").
79. **Pair an older phone build.** Install a phone build from before this change against a Mac
    with it, and run a Flight Control round on the Mac for a few minutes. The old phone stays
    connected and shows sessions as before. Wrong: the old phone's connection drops or loops
    when an intake changes.
80. **Pause a run from the phone.** With a run in the air, open the intake: the strip has a row
    of five keys under the tape — Pause, Step, Major, Review, Stop — with only Pause and Stop
    lit, and the strip is its usual few lines tall. Tap Pause: the key reads "Pausing…" at
    once, and within about two seconds the Mac's control bar shows paused and the phone's
    strip reads "· PAUSED". Until then the Pause key is off (a second tap does nothing) but its
    "Pausing…" reads at full strength, and Stop stays lit. Wrong: no change on the tap, a
    second tap that queues a second pause, or a strip that swells to fill half the screen
    around its keys.
81. **Stop a run from the phone, and change your mind first.** Tap Stop: a dialog titled "Stop
    the run?" names the round in its message, with **Stop Run** in red and Cancel. Cancel: the
    run carries on and nothing reaches the Mac (its log shows no `intake.tape`). Tap Stop
    again and choose Stop Run: the key reads "Stopping…", every key dims, and the Mac's run
    stops. Wrong: a run that stops without the dialog, or Stop Run as the bold default.
82. **Tap versus long-press on a play key.** Paused, tap Step: one round runs. Long-press Major
    for a second: a haptic tick, the small dot above the keys moves to Major, and the Mac's
    control bar moves its default dot too — and NO round starts. Then hold **Pause** (while
    running) and **Stop** each for a full second and let go: the long-press belongs to the play
    keys only, so a firm press on either still acts — Pause reads "Pausing…", Stop opens its
    dialog. Wrong: a long-press that also plays, a tap that moves the dot, or a held Pause/Stop
    that does nothing.
83. **Add and remove a Refine round.** The Rounds header reads "Rounds · Refine ×N" with − and
    +. Tap +: the count reads N+1 on the phone and the Mac's plan shows the extra round. Tap −:
    back to N. Neither asks first. Wrong: a count that changes on one end only, or a + still
    lit once the Refine stage has finished.
84. **Note a phrase with bold in it.** Open the plan at the head. Select a phrase that runs
    across **bold** or `code` text, then open the selection menu: Copy, and after it **Note…**
    (the arrow may be needed on a narrow selection). Note… opens a half sheet quoting the
    phrase; pick Must change, type, tap Add. The card shows "Not yet sent" for a moment, then
    becomes a pending note. On the Mac, the notes rail shows the note on exactly that phrase.
    Wrong: no Note… in the menu, or the Mac pinning it on another paragraph (a phrase it
    cannot find lands on the whole passage — never on a different one).
85. **Note a passage from its menu.** Tap the ⋯ beside a paragraph: "Add note to this passage"
    (and "Show N notes" when it has some). Choose Add: the menu closes and the sheet rises,
    reading "About this passage". Wrong: the sheet failing to appear, appearing and dropping
    at once, or the menu and sheet fighting (a second tap needed).
86. **Type in the note sheet at half height.** Open the sheet and leave it at its half-height
    stop. The keyboard rises: the text field stays visible above it, with the kind chips and
    Add reachable. Type three lines. Wrong: the field hidden behind the keyboard, or the sheet
    jumping to full height on its own.
87. **Add a plan-wide note.** At the foot of the plan, "Add a note to the whole plan": the sheet
    reads "About the whole plan" and offers no Highlight. Add one. On the Mac it appears with
    no anchor. Wrong: a Highlight chip on this sheet, or the Mac pinning it to a passage.
88. **Delete a pending note from inside its notes sheet.** Tap a passage's "1 note" badge; in the
    sheet, tap Delete on a note you left: a "Delete this note?" dialog opens over the sheet
    with **Delete Note** and Cancel. Delete Note: it is gone on the phone and from the Mac's
    rail. Wrong: no dialog (a dialog anchored under a sheet never shows), or a delete with no
    question asked.
89. **Leave the reader with a note the runner has not read yet, and come back.** While a round
    is running (so the runner will not fold your note until the round ends), add a note and
    wait for "Not yet sent" to clear. Go back to the intake, then open the plan again. The
    outbox that keeps an acked-but-queued note on screen belongs to the reader, so on re-entry
    the note may be absent from the phone until the runner folds it at the round's end; then it
    appears as a pending note. On the Mac it is in the notes rail throughout. Wrong: it never
    reappears on the Mac.
90. **Pull the network mid-send.** Type a note, turn on Airplane Mode, tap Add. The card stays
    with its words; within about ten seconds "Couldn't reach your Mac." appears (or, if the
    link dropped with the note already written, "Lost the connection — your Mac may not have
    got this.") and the card offers Retry and Discard. Turn the network back on and Retry: exactly one note reaches the
    Mac. Discard instead asks "Discard this note?" first. Wrong: the words lost, two notes on
    the Mac after one Retry, or a Discard with no question.
91. **Tap a key while disconnected.** With Airplane Mode on, the keys and ± are dimmed and do
    nothing. Wrong: a tap that seems to do something, then fails later.
92. **Refuse a stale key.** Pause on the phone, then press Play on the Mac before the phone
    refreshes, and tap Pause again on the phone: at worst a message in words ("That isn't
    possible right now."), and the screen catches up. Wrong: a raw code with no words, or a
    key stuck in its in-progress word.
93. **Pair this phone with an older Mac** (a Mac build from before the phone could steer). A
    run's strip has NO transport row, the Rounds header has no ± and the reader offers no
    Note…, no ⋯ and no "Add a note to the whole plan" — and the phone stays connected. Wrong:
    any of those controls showing (the Mac would drop the connection on the first command).

94. **A claude menu that is not a question, answered from the phone** (`/login`, `/model`, a
    resume picker). Get a claude tab to one — on a Mac with a signed-out claude account, `/login`
    is the easy way to a "Select login method:" list. For the first few seconds the row says
    "Waiting for you" with no card; that is the debounce, and a card appearing at once would be
    this feature reading the screen during the ordinary status-file race. After ~5 seconds a card
    appears titled with the line above the list, with one button per row. Tap one: the Mac's
    cursor must move to that row and Return must follow, and the terminal must show the screen
    that row leads to. Then, on the Mac, move the cursor with the arrow keys while the card is up:
    the card must NOT blink or vanish (the identity ignores the cursor). Tap a row after pressing
    Escape at the keyboard: the phone must say "Your Mac has moved on from this" and no key may
    land. Tap the corner ×: the menu must close as with Escape. The card must show NO "Type
    something" field — a menu has no such row. **And open the first-run theme picker** (a fresh
    claude config dir, before any login): its rows read `❯ ✔ Dark mode` with no numbers, and the
    phone must show "Waiting for you" with NO card. A card there would press a wrong row.
95. **A real `/login` from the phone, end to end.** Only hardware and a real Anthropic account
    can prove this; every part of it is covered by tests except the browser and the pasted code.
    Use a throwaway tab whose `CLAUDE_CONFIG_DIR` has no credentials. On the phone: tap
    "1. Claude account with subscription" on the menu card. The Mac's terminal moves to "Browser
    didn't open? Use the url below…" and, within the next tick, the card becomes **"Sign in to
    Claude"** with an "Open sign-in page" button, a code field and a paste button. Tap the
    button: Safari opens inside the app (a sheet), on `claude.com`, and it must offer
    "Authorize" if you are already signed in to claude.ai — not a login form — and it must NOT
    go to `localhost`. Authorize; the page shows a code. Copy it, swipe the sheet away, tap the
    system Paste button (iOS must not ask permission to read the pasteboard), tap "Send code".
    On the Mac: the code appears in claude's field and Return follows. **Check that the keyboard
    does not hide the field**, which no suite can see. Then tap the corner × on a second, fresh
    attempt: claude must leave the sign-in, as with Escape. Finally, watch
    `~/Library/Logs/flight-deck-prompt.log` and `log show --predicate 'category == "prompt"'`
    over the whole thing: `opened … kind=screen-menu rows=3`, `opened … kind=signin`,
    `answer … code=ok`, and **no** URL, `state=` or option label in the unified log (labels are in
    the file's `detail`; the sign-in has no detail at all).
96. **The screen after a sign-in — NOT YET CAPTURED, so nothing here may be assumed.** Nobody
    has seen what claude draws after the code is accepted: success with "Press Enter to
    continue", or a further numbered menu, or something else. The unit suites cannot say, because
    no one could capture it without a real login. After item 95's Send, record what the terminal
    shows and what the phone shows. The contract: a screen with a numbered list and a cursor
    becomes a menu card (item 94); anything else — "Press Enter to continue" included — leaves
    the session at "Waiting for you" with NO card and NO wrong press, and you finish it at the
    Mac. Wrong: a card for something that is not a menu, or a Return the phone sent that you did
    not tap. Capture the screen into `Tests/FlightDeckTests/Fixtures/Claude/` (provenance and
    sha256, as `login.captured.provenance.json` does) so the next reader has it, and if it is a
    menu, add a test beside `ScreenPromptReaderTests`.
97. **Version skew, both ways.** (a) A phone build from before this against this Mac, with a
    `/login` menu up: it draws the menu card (it is an ordinary question offer under a `screen:`
    id, so the phone's existing offer rule shows it) and taps work; on the paste-code screen it
    shows "Waiting for you" with no card, because it does not know the `"signin"` kind — and it
    must not crash or lose the rest of the session list. (b) This phone against a Mac from
    before this: "Waiting for you" on both screens, exactly as before. Wrong: a decode failure,
    a blank session list, or a card with a button that does nothing.

98. **Choose fidelity from the phone.** Start an intake on the Mac and leave it at the fidelity
    choice. On the phone's intake screen the Fidelity section lists Single task, Sketch, Feature
    plan and Full plan, with triage's pick marked "Recommended" beside its reason. Tap Full plan:
    a confirmation says it starts paid agent rounds; Cancel does nothing. Tap again and Start:
    within a couple of seconds the Mac's intake leaves the choice and begins shaping with the
    Full plan configuration, and the phone's screen follows. Also try it on a parked intake. Wrong:
    a tap that starts at once with no question, a second start from one tap, the Mac still
    waiting after Start, or any wording that names the fidelity or an agent by an internal term.
99. **Refusals in words.** Choose on the phone, but first choose on the Mac so the intake has
    moved on: the phone says "This intake has moved on." and the screen catches up. Wrong: a raw
    code or a stuck Start.
100. **The round inspector while choosing.** Tap the info button beside each fidelity (not
    Single task, which has none): a read-only list by stage (Draft, Synthesis, Refine, Encode,
    Polish) naming each agent and model the way the Mac does ("Claude > Opus 5.5", never an id),
    its effort, "Account: ..." for a role that holds its own account or pool, a drafter's persona
    and any fallback, then
    rounds, cross-check, fresh eyes + dedup and default play. It matches what the Mac's own
    Rounds inspector shows for the same fidelity. Wrong: a missing agent, or the word "seat". (On
    a Mac that takes edits the list is the editor: see item 103; against an older Mac it stays
    read-only.)
101. **The round inspector while shaping.** Once started, a Rounds row appears on the intake
    screen. Open it, then edit an agent or a cap in the Mac's Rounds inspector: the phone shows the
    change within a poll, and the title reads "..., customized". Wrong: the phone showing the stock
    configuration after a Mac edit.
102. **Version skew for the chooser.** This phone against a Mac from before this: the Fidelity
    section keeps "Choose fidelity and start on your Mac for now." with no buttons and no Rounds
    row, and the phone stays connected. An older phone against this Mac shows the old text and
    decodes the detail. Wrong: a chooser that does nothing, or a dropped connection.

103. **Editing rounds from the phone.** Open a fidelity's info button. Each role has a model menu
    (agent, then its models, the same names as the Mac's), an Effort picker only where the model
    has levels, an Account picker only where the agent has more than one account or pool, and a
    Fallback menu with None. Reviewer, integrator and polisher can alternate: add, move, remove
    and "Use one agent". Rounds steppers, Cross-check, Fresh eyes + dedup and Default play are
    there too. Edit something, go back: the fidelity reads "Edited" and Start sends the edit; the
    Mac's inspector then shows it, "customized". Once shaping, the same screen edits the running
    rounds with Revert and Save; a role whose stage already ran says "already ran" and is
    disabled, and while a round runs everything is disabled under "Pause to change agents.". Wrong:
    Start running the stock agents after an edit, a stage that ran taking an edit, a raw id or an
    internal word anywhere, or a stale edit overwriting a change made on the Mac meanwhile (change
    the Mac's config after opening the phone's screen, then Save: "The plan changed — reopen it and
    try again.").

104. **File links open in the app.** In a conversation, tap a link to a local file — a relative
    `[HANDOFF](docs/HANDOFF.md)`, an absolute `/Users/…/plan.md`, a `file://` URL, and a
    `Foo.swift:42` / `#L42` link — in prose, in a tool result and on an item's detail screen.
    Each pushes a viewer titled with the file name, its full Mac path and size under the title.
    Markdown reads like the plan reader (serif prose, code in monospace, tables as grids) with no
    notes column or passage menu, and front matter shows as a YAML block; a relative link inside
    it opens the file beside it. A `.txt`/`.log` reads in the body face with open line spacing; a source file in monospace on the terminal's background, coloured the way the timeline colours a fence
    in that language (a block comment crossing a chunk boundary stays green on both sides),
    scrolled to and washing the linked line. A big log draws its first
    screen at once and buffers on as you scroll, stopping at 16 MB with "Showing the first …". A
    large photo or screenshot arrives quickly and the caption reads "6000 × 4000, shown at …";
    pinch and double-tap zoom. An `.html` file renders as a live page, titled with its `<title>`:
    its stylesheets, scripts, images, fonts and frames load from the Mac, including ones up a
    level (`../assets/site.css`) and root-absolute ones (`/css/site.css`, read against the
    project); CDN scripts and fonts load from the web. A link to a sibling page navigates in
    place (swipe back to return), a link to a `.md` or source file opens the native viewer, and
    a web link opens Safari. A page outside the session's project reads only its own folder. A web link, a directory link (`docs/superpowers/specs`) and a `.zip`
    keep their old behaviour. Against a Mac from before this the viewer says "Update Flight Deck
    on your Mac to open files from the phone." Wrong: a spinner that never ends, a split character (`�`) mid-file, or the whole file fetched
    before anything draws.

105. **Start an intake from the phone.** On a project with Flight Control on, press and hold the
    header's + : "New Intake…" is the first row, a divider, then the session rows. (A plain tap
    still opens a new session.) The sheet reads Cancel · New Intake · Triage, with the Project row
    preselected to the header you used and a large "Describe the outcome…" field with the
    keyboard up; Triage is dimmed until there is text. Type, tap Cancel, reopen: the text is
    still there, and a different project has its own draft. Tap Triage: the sheet closes onto the
    new intake's screen ("Sending to your Mac…" for a moment at most), the Mac shows the intake
    triaging with the same text, and the draft is gone from the sheet. Wrong: the + tap opening the
    sheet, the intake missing from the Mac, the draft surviving a successful Triage, an error
    flashing on the new intake's screen. Then Airplane Mode on and Triage: the sheet stays up
    with "Not connected to your Mac, so this wasn't sent." and the text intact. Last, turn
    Flight Control off for the project on the Mac and Triage from a sheet that was already open:
    back on the sheet with "Flight Control isn't turned on for that project on your Mac." and the
    draft intact. Version skew: this phone against a Mac from before this shows no "New Intake…"
    row anywhere and stays connected.

106. **Bare URLs and bare file paths are taps.** Ask an agent for a reply that holds
    `http://<this Mac>.local:8731/x.html`, a raw `http://192.168.…:8731/x.html`, one with a
    `?query#frag`, and one followed by a full stop, a comma and `)`; then `docs/MOBILE.md`,
    `` `Sources/FlightDeckMobile/FilePathLinks.swift:40` ``, `~/…/some.txt`, a `.png` the agent
    wrote, and `docs/NOPE.md`. Each URL is tinted and opens Safari on exactly the address, with no
    stray punctuation. Each real file turns tinted within a second of the row appearing, in a
    paragraph, in a list item and on the detail screen, and opens the viewer (the `:40` one
    scrolled to line 40). `docs/NOPE.md`, `Node.js`, a version number, a path inside
    `` `cat docs/MOBILE.md` `` and anything in a fenced block stay plain. `src/lib.rs` is never
    linked to the web. Wrong: a link to `x.html%60`, a missing file that links, a row that
    jumps or re-measures when its paths resolve, or the list stuttering while a long conversation
    first loads (every distinct path is one zero-byte `file.read`, at most four at a time:
    `FilePathIndex`).
107. **Voice: speak to a busy agent, and read an open plan or question.** Needs voice mode on and
    a Mac running the build with these fixes. With an agent mid-run, speak a prompt: it appears in
    the session at once, not after the run. Open a plan and say "read it": the plan is read about
    40 words at a time, with the offer of the rest, and "read more" continues it. With a question
    open, "read it" reads the question and its options, and "read more" reads it again. Then
    leave an unsent draft of several lines in that session's input box on the Mac (or a dialog
    open there), so the Mac cannot type; speak a prompt and leave the Mac alone for 15 minutes:
    voice says "<session> never got your message: ..." (at the next turn on if voice was off).
    With no draft and no dialog the Mac types at once and there is nothing to lose.
    Wrong: a prompt held until the run ends, "Nothing to read." with a plan up, or a lost prompt
    that is never mentioned.
108. **Tower phone tests (spike/tower-phone-tests).** Two questions for the phone half of the
    voice control tower (spec `2026-12-16-voice-control-tower-design.md` §6), answered on a real
    iPhone before that half is designed. They need the throwaway build from branch
    `spike/tower-phone-tests` (never merged), put on the phone with `./scripts/deploy-phone.sh`
    from that branch's worktree. To turn a test on: turn voice mode **off**, then open
    More › Voice settings… and scroll to "Tower tests (spike build)". Each test has its own
    switch; both start off, and with both off the build behaves as master does. With a switch on,
    the section shows the state, the audio route, the output (Out) and input (In) levels, the
    text being heard now, the last utterance heard, a count of recognitions and a log. "Copy log"
    puts the whole log on the clipboard.

    **Test 1: talk over the phone's speech.** Turn on "Test 1: talk over". Echo cancellation
    starts as "Voice processing, mode .default"; the other choices are mode `.voiceChat` (the
    setting voice mode dropped in November because the speaker was too quiet) and Off (for a
    loudness baseline). Keep "Loudspeaker" on. Put the phone on a table at full volume.
    1. Tap "Speak a long line" (about 30 seconds of speech) and walk to the far side of the room.
    2. Note whether you can follow every word from there.
    3. While it speaks, say one or two words at a normal volume, for example "stop there".
    4. The speech must stop within about a second. "Stopped by" shows the words it heard.
    5. Tap it again and say nothing: the line must play to the end. If it stops by itself,
       "Stopped by" shows what it took for speech (its own voice leaking through).
    6. If the line is too quiet, raise "Speech boost" and repeat. Note the lowest boost that is
       loud enough, and whether the speech then breaks up or distorts.
    7. Repeat steps 1 to 5 with echo cancellation on mode `.voiceChat`, then on Off.
    8. Repeat steps 1 to 5 with a headset (AirPods or a wired one), loudspeaker on.
    Pass: on the loudspeaker, a word said over the line stops it, silence never stops it, and the
    line is still loud enough to follow from across the room. Record the result for each echo
    mode, the boost needed and the headset result.

    **Test 2: the mic while the phone is locked.** Turn on "Test 2: locked" (Test 1 can stay off).
    1. Say a short sentence. "Recognitions" goes up by one and "Last heard" shows it.
    2. Lock the phone with the side button. Note whether the orange mic indicator (the dot at the
       top of the screen, or the Dynamic Island) appears, and whether it stays on.
    3. Every 30 seconds the phone says "I last heard: …", or "I heard nothing" when it has heard
       nothing new since the last readout.
    4. Keep it locked for 10 minutes. Talk to it a few times: say a different sentence each time
       and listen for it in the next readout.
    5. Unlock it, open the section, and check the count and the log. The log has a line for each
       recognition, each readout, the lock and unlock, and any interruption or restart.
    Pass: after 10 minutes locked it still hears you, and the 30-second readouts continue to the
    end. Record whether the orange indicator stays on while locked, and if the readouts stop, the
    time they stopped (from the log).

    Results go to the session that built the spike, which adds them to the phone half of the
    tower plan. For each test, give the phone model, iOS version, the pass or fail, the notes
    asked for above, and the copied log. Afterwards the master build goes back on the phone with
    `./scripts/deploy-phone.sh` from master.

    **Results (iPhone 15 Pro, 2026-12-21 and 2026-12-23).**
    - *Test 1, talk over: pass* on the loudspeaker with "Voice processing, mode .default". A word
      said over the long line stopped it, silence did not, and it stayed loud enough to follow.
      `.voiceChat`, Off and a headset were not tried. So the phone half can keep the mic open
      while the tower speaks, with no tap to cut in.
    - *Test 2, locked: pass for 9.5 minutes,* then a phone call ended it. The run of 2026-12-21
      failed only because the spike itself stuck (below); the run of 2026-12-23 heard 16
      utterances while locked, with all 19 readouts on time and the engine on at each one. The
      orange mic light stayed on (as the spec expected).
    - *A phone call takes the mic away for good while locked.* At 09:30:41 the call began an
      interruption; when it ended (09:31:16) the restart failed with "Session activation
      failed": an app in the background could not reactivate its record session. The phone
      plan must retry activation after an interruption ends, and if it still fails, say so once
      ("I lost the mic, open Flight Deck to bring it back") instead of going quiet.
    - *`AVSpeechSynthesizer.write` never delivered its end-of-utterance marker* (an empty
      buffer) on any of 20 readouts, so a player completion keyed on it never fires. The
      spike's fallback (3 s past the scheduled audio) carried on each time. The phone plan must
      end a line by the audio it scheduled, or by the synthesizer delegate, never by that
      marker alone.

107. **Watch a branch land.** Run two intakes in one project, so the second works on its own branch,
    and let a wave of the second one finish. Its row reads "LANDING" in grey with the task count,
    and under it the Mac's line and a running clock ("Landing wave 2 · running tests · 4:12"). Its
    screen's card adds "On branch fc/…", which the row does not show. Then make the landing stop
    (change the same file on main three times while its tests run), with the phone on the Sessions
    list: the row turns orange, its count, time left and pause button stay, and one banner gives the
    Mac's line as the reason. The card says "Handle this on your Mac for now."; there is no Retry on
    the phone. Tap Retry on the Mac while the banner is up: the banner goes. Stop it again and, with
    it stopped, let an agent block: a second banner says the intake is blocked. With VoiceOver on,
    the reason is read even when it comes just after the banner. Wrong: a checkmark or an orange row
    while the landing goes on, a banner that says the swarm paused, or a line that is only a clock. Version skew: a phone from before this reads
    "Executing", and "Blocked" for a landing that stopped.

## A second checklist: the iOS plumbing

The hundred and seven items above test the *feature* — that pairing, replication, resume, revocation,
typing into and answering a live agent, and watching and steering Flight Control behave. These fifteen test the *app*, and they are
separated because they have a different character: each one was identified during review or
execution as something no amount of reading or type-checking on the build machine could settle,
and each has a specific observable outcome.
Everything reviewers *could* settle by reading has already been settled and is deliberately
absent here — a checklist that lists the answerable alongside the unanswerable is one nobody
finishes.

The camera lifecycle — items 1 and 2 — is the least-proven code on this branch, and it is
worth knowing why before deciding what to check first. That path went through three review
rounds, and each one found a real defect the previous had introduced or missed: first it never
stopped the capture session at all; then a fix that cleared the delegate raced its own
assignment; then a `deinit` fallback that could never run, because it captured `[weak self]`
and `self` is always nil by the time a deinit-scheduled block executes. None of the three
defects was catchable by anything available on this machine — not the unit suite, not
`build-ios.sh`'s type-check, nothing. `QRScannerController.stop()` and its `deinit` are the
result of that third round, and this checklist is how the fourth defect, if there is one, gets
found.

1. **Dismiss the pairing screen and watch the camera indicator go out.** The definitive test
   for the teardown path, and the single highest-value item here — see above. If the orange
   dot stays lit, the chain `dismantleUIView` → `QRScannerContainerView.teardown()` →
   `QRScannerController.stop()` → `stopRunning()` is broken somewhere along its length.
2. **Confirm `QRScannerController.deinit` actually runs** — a breakpoint or a print in a debug
   build. `AVCaptureMetadataOutput` may retain its delegate (its header declares the property
   with no ownership qualifier, so this is genuinely unknown), which would mean the controller
   never deallocates and the camera runs for the life of the process. Clearing the delegate in
   `stop()` is what is supposed to prevent that; this is how you find out whether it did.
3. **Time the pairing screen's first appearance.** `startRunning()` now runs off the main
   thread; the check is that there is no visible hitch, especially on a cold launch while the
   camera warms.
4. **The first-launch camera prompt**: it appears over the pairing screen, and granting it
   transitions to a live preview without needing a relaunch.
5. **Scan a real code from a real Mac screen**, at the distance someone would actually hold a
   phone. Nothing on the build machine can test this — a simulator has no camera — so the
   decode, the dedup-by-last-string, and the preview layer's sizing are all unexercised until
   this runs.
6. **Watch the keychain write on the first successful scan.** `KeychainPairedMacStore.save`
   traps via `assertionFailure` on any unexpected status, and a debug build on hardware
   without the right keychain entitlement will hit that the instant pairing succeeds. It is
   the first thing that runs after a scan, so it is the first thing that can fail.
7. **Adopt and unpair, and watch the root view re-route both ways.** `FlightDeckMobileApp`
   picks `PairingScreen` vs. `FleetListScreen` by reading `@Observable` state directly in a
   `Scene`'s content closure — a known-fragile spot; this is the one item flagged in review as
   plausible-but-unproven rather than merely unverified.
8. **Look at the layout.** The status glyph column lining up down the list, failure copy
   wrapping rather than truncating, and the toolbar button and confirmation dialog landing
   sensibly. (The manual-entry field no longer holds ~300 characters of base64; what to look
   for there is item 12.)
9. **Background and foreground the pairing screen.** AVFoundation's interruption handling is
   untested here and interacts with the teardown path above.

Items 10-15 are the typed path, and what is unproven there has narrowed since they were
written: `FlightDeckMobileTests` now runs the field's own rewriting and the failure-message
mapping (see "Running the unit suite"). What remains is everything a test process cannot see.
`screencapture` is denied on this machine, and no assertion on this side has ever looked at a
keyboard or at a network.

**A pixel is now reachable, though, and the earlier claim here that it was not is wrong.** The
offscreen `layer.render(in:)` technique that proved the Mac's sheet *does* transfer to the
simulator, on one condition the first attempt missed: the hosting controller's view must be in
a `UIWindow` that has been made key and visible, with a run-loop turn before the render.
`drawHierarchy(in:afterScreenUpdates:)` yields a blank image there whatever you do, which is
what the "renders blank without a window" note above was really recording.

That is how `SessionTimelineScreen` was checked at Task 4 — a real list, in a real window,
drawing "Load earlier", three monospaced rows with their disclosure chevrons, and a
"Working — 2 subagents" footer. It is deliberately not a committed test: what it proves is that
something rendered, and the assertion that would guard it is a count of collection-view cells,
which is exactly the brittle shape this file warns against. Reach for it when a screen changes
shape and you want to *look* at it, not to hold it in place.

**And it is how the Markdown work was judged.** MarkdownUI's theme was chosen against four
*real* assistant messages pulled out of this machine's own transcripts — a heading with a
bulleted list, a fenced block, a paragraph of inline code and bold, and one long unbroken
paragraph — rendered before and after in both themes at 402×874. The PNGs are in
`.superpowers/sdd/ui-renders/markdown/`. Three things only the renders could settle: that a
2em `heading1` is a banner on a phone column and had to come down to 1.28em; that the row's
height clamp cutting **mid-line** is what makes it read as "there is more below" rather than as
the end of the message; and — the one that matters most — that a screen of rendered prose sat
directly above the tool cards leaves them untouched, `** TEST FAILED **` still literal in a
result panel and a `Read`'s numbered lines still numbered lines rather than an ordered list.

**And it is how prose came out of the drill-down and onto the timeline.** The row used to cut
every message at fourteen lines' worth of height with a chevron into a screen that repeated it
word for word — and 75.7% of the 7,987 real assistant messages on this machine are shorter than
that clamp, so three times in four the chevron led to nothing new. Before and after, both
themes, five scenes drawn from real transcripts, in
`.superpowers/sdd/ui-renders/prose-full/`: a four-line reply, a heading-and-list answer, a
fenced-code answer, an answer past the ceiling, and the whole fixture conversation with prose
among the tool cards. Four things only the renders could settle:

- **The chevron had to go, and the render is the argument.** A `List` floats its disclosure
  indicator at the row's vertical centre. Unclamped, the heading-and-list answer is 970pt tall
  and the long one 2,804pt — so the chevron ends up a screenful or two from anything, pointing
  at a screen with the same words on it. Prose rows are no longer `NavigationLink`s; Copy moved
  onto the row as a long-press, since that was the only thing the detail screen still offered
  them. Rows that really do hide something — tool cards, thinking, `.prompt`, `.unknown` — keep
  both the link and the chevron.
- **A ceiling is worth having, and 120 lines is where it went.** `unbounded-light.png` is one
  real 201-line answer with nothing bounding it: 4,067pt, six screenfuls, the conversation
  nowhere in sight — and the worst case is not that answer but a 64 KB paste in a user turn,
  which is around a thousand lines. At 120 the same message still reads for four screenfuls
  before it stops. 98.8% of real assistant messages never reach it.
- **The ceiling has to say so at the cut, not at the row's centre.** With the chevron two
  screenfuls up, the only signal left was the mid-line cut. `after/very-long-*.png` is the cut
  with "Read the whole message" directly under it, legible in both themes — the dark one
  checked, because that is where this branch has already lost a control to vibrancy once.
- **The tool cards are untouched.** `after/mixed-*.png` is the whole fixture conversation:
  answers set whole in the system font, `** TEST FAILED **` still literal in a red result
  panel, a `Read`'s numbered lines still numbered lines.

Two notes on the method. The blank-render trap bit twice and both times the harness caught it
rather than a human: the screen scrolls to its newest row on the first page, so any scene whose
content passes the window height comes back an empty PNG — the fix is a canvas taller than the
content, and the guard is a check that no two of the ten PNGs are byte-identical, which is what
reported it. And the harness was deleted before the commit, as every harness on this page has
been.

**And it is how a long answer came to open in place — and how the first attempt at it was
caught drawing a control that did nothing.** The row's ceiling used to end in "Read the whole
message" and a push; it now ends in a **More** link that expands the row where it stopped, and
says Less to put it away again. Four scenes in both themes at 402pt wide, drawn from real
transcripts, in `.superpowers/sdd/ui-renders/expand/`: a real 119-line answer just under the
ceiling with no link at all (2,341pt), a real 134-line one collapsed with the link at the cut
(2,527pt), the same message expanded (2,771pt), and a conversation where a collapsed answer sits
directly above a `Read` card so the link's weight is visible beside a tool heading. Two things
only the renders could settle:

- **The clamp and the link were two different measurements, and one of them missed.** The row
  bounded Markdown by *height* — `23pt × 120 lines`, clipped — while the link was decided by a
  line count estimated at 42 characters to the line. Real prose fits more than 42, so the
  estimate runs ten to fifteen per cent high, and the 134-line answer laid out at **2,770.67pt
  collapsed and 2,770.67pt expanded**: the clamp never bit, the row drew More, and tapping it
  moved nothing. Four of the nine over-ceiling messages in this machine's transcripts sit in
  that dead band. The fix is that a collapsed row is handed a shorter *document*
  (`TimelineStyle.proseText`) rather than the whole one behind a height clamp, so the two are
  the same count of the same characters by construction — and a collapsed row now parses a
  fraction of a 64 KB body instead of laying all of it out and throwing most of it away.
- **The link had to be a control, not a chip.** In `.secondary` at `.caption2` it reads as a
  third line of footnote beside the scissors chip. Accent-coloured with a chevron pointing the
  way the content is about to move, it reads as something to tap — legible in both themes, the
  dark one checked, because this branch has already lost a control to vibrancy once.

**And it is how the question "does an expanded row survive a scroll" was answered by measuring
rather than by arguing.** That one did not need a picture — `ProseExpansionRecyclingTests` is
committed, unusually for this page, because what it looks at is a *number*: it mounts real rows
in a real key window, scrolls six thousand points away and back, and reads the row's height off
the collection view's layout. The answer is yes. The finding worth recording is the control it
carries: a probe row that keeps its own `@State` **does not lose it** — SwiftUI recycles the
cell and keeps the state box, at 30, 200 and 600 rows, and keeps it even when the row leaves the
feed outright. The received wisdom that a lazy `List` discards row state is not true here, so
`SessionTimelineScreen.Expansion` sits on the screen for two other reasons: a row that is a pure
function of a flag cannot be affected by any `List` behaviour, and a decision reachable without
SwiftUI is a decision a test can run.

**And it is how the tree and the Markdown were merged into one detail screen.** The two landed
independently and each rewrote the same block, so what had to be looked at was not either
feature but the seam: that the three ways a body is drawn stay mutually exclusive and that the
grey panel goes exactly where it belongs. Six screens in both themes at 402×874 —
`.superpowers/sdd/ui-renders/merged/` — a heading-and-list answer and a fenced-code answer
(Markdown, no outer panel, the fence's own fill standing off the page in BOTH themes), an
`AskUserQuestion` input as a tree and the same body switched to Raw (`showsRaw:` exists for
this: there is nothing to tap in a `layer.render(in:)` pass), a cut 64 KB `Read` with no toggle
and its scissors notice intact, and a `Bash` call whose JSON input is a tree directly above a
result that is not JSON and is therefore monospaced text. That last one is the whole merge in a
single screen.

**And it is how the composer's surface was settled — by finding a defect that only exists in
the dark.** Six states in both themes at 402×874, in `.superpowers/sdd/ui-renders/composer/`:
an empty field on a live claude session, a typed draft with Send enabled, a message in flight,
one accepted and waiting on the Mac, a failed one with its reason and its Dismiss, and a codex
session showing the sentence and no field. The first construction was `.background(.bar)`, and
the light render looked fine. The dark one was the evidence: a `Material` background makes
SwiftUI blend `.secondary` content over it **vibrantly**, and the outbox row's own message text
and the Send glyph both went to invisible against black — three of the dark PNGs came back
byte-identical, which is what a state that draws nothing looks like. A `Divider` over
`systemBackground`, and a two-layer `.palette` Send glyph with the arrow punched out in the
page's colour, is what replaced it; it also gave the bar the top edge it never had in *either*
theme, since a `.plain` list and a bar material are the same colour. Two caveats on the method:
the seeded-draft states are rendered against a rebuilt mount rather than the real screen —
there is nothing to type into in a `layer.render(in:)` pass, which is what `PromptComposer`'s
`draft:` parameter is for, exactly as `TimelineBodyBlock.showsRaw` is — and the harness was
deleted before the commit, as every harness on this page has been.

**It is also how the timeline's design was chosen**, rather than argued. Three whole screens —
a dense monospaced transcript, a chat thread, and the structured feed that shipped — were built
against one fixture conversation holding a real `Bash` call with multi-line output, a long
assistant message, a thinking block, a 64 KB truncated file read, a failed command and an
`.unknown` kind, and rendered in both themes at 402×874. The renders settled two things reading
the code did not: monospaced prose fits about 38 characters to the line on a phone and turns a
long answer into a grey wall, and a `.toolResult` rendered through the command slot showed the
*first line* of that 64 KB read and dropped the rest. The PNGs are in
`.superpowers/sdd/ui-renders/`. Two traps, both cost a round of confusion:

- **A programmatic `scrollTo` renders BLANK offscreen.** Every target tried — a 1pt trailing
  sentinel, an 8pt one, the last row's own id — produced the same empty PNG, with and without a
  `CATransaction.flush()`. `layer.render(in:)` does not see a scrolled `List`. This is a limit
  of the technique, not a bug in the screen: the same scroll captured through
  `xcrun simctl io <udid> screenshot` shows it working (that grab is
  `ui-renders/verify-opens-on-newest.png`).

  **It bit a second time, on a whole screen that scrolls itself**, so treat it as the rule
  rather than as one bad scene: the prompt card's in-conversation render came back blank
  because `SessionTimelineScreen` scrolls to its newest row on the first page, and a longer
  settle changed **nothing** — byte-identical PNG. The test for "is this the blank trap" is
  cheap and worth doing before any debugging: render the scene twice at different content and
  compare bytes. Identical files mean nothing was drawn. **If the screen scrolls itself,
  reach for the framebuffer grab below first**; `layer.render(in:)` is for a subview you mount
  yourself at a size that fits.
- **For a framebuffer grab, the window must be attached to the app's `UIWindowScene`** and sit
  above the host's own window (`windowLevel = .alert + 100`). A `UIWindow(frame:)` in a
  scene-based app belongs to no scene and is never composited — the screenshot comes back
  showing `PairingScreen` instead, which is the host app underneath. The camera prompt in that
  grab is the host app's pairing screen behind the harness window; it is not part of the
  design.

  **The grab is two processes, so it needs a handshake, and the window must be held up across
  it.** The test process cannot take the screenshot — `xcrun simctl io <udid> screenshot` runs
  on the host — so the in-app side puts the scene up, writes a file to say it is ready, and
  then *waits* on a second file the host writes after the capture before it tears the window
  down. Without the wait the window is gone by the time the shutter falls and the grab shows
  the host app again, which reads exactly like the no-scene mistake above. The states drawn
  this way are produced by **driving the real model** rather than by assigning a state — there
  is nothing to tap in a render pass, which is what `PromptComposer`'s `draft:` and
  `TimelineBodyBlock.showsRaw` exist for.

10. **Type with a hardware keyboard, and paste a lowercase code.** Both come out
    `XXXX-XXXX-XXXX` in uppercase, with `O` read as `0` and `I`/`L` as `1`. The rewrite itself
    is now covered — `TypedCodeFieldTests.testTypingIsUppercasedGroupedAndDisambiguatedAsItGoes`
    runs exactly that string — so what this item still tests is the wiring around it: that
    `.onChange` fires for a paste and for a hardware keyboard at all.
    `.textInputAutocapitalization(.characters)` is only a hint to the *software* keyboard and
    unobservable from a test either way, and `.autocorrectionDisabled()` is the other half:
    twelve arbitrary symbols are exactly the shape autocorrect turns into a word, and a field
    that quietly "corrects" one produces a checksum failure whose cause is invisible.
11. **Insert a character into the middle of a complete code and watch the caret.** The
    `.onChange` handler reassigns `field.text` on almost every keystroke, and SwiftUI moves the
    insertion point to the end of the string when `text` is reassigned — so a mid-string
    correction may strand the caret at the end and scatter the rest of the fix. The re-entrancy
    guard is the other half of that line: `TypedCodeField.reformat()`'s `if formatted != text`
    is what stops the rewrite re-firing itself, and a loop shows up as a field that freezes or
    eats every second keystroke, not as a crash. That guard is *unfalsifiable* by a unit test —
    removing it produces the identical string, and it only loops once SwiftUI re-fires
    `.onChange` — which is why a test for it was written and then cut.
12. **Look at the pairing screen on the smallest phone you have.** Three outcomes, none
    observed: the typed-code section sits below the square QR without the screen scrolling or
    the QR being squeezed; the Pair button reads as *disabled* until a full-length code is in
    (the *rule* is covered by
    `TypedCodeFieldTests.testThePairButtonEnablesOnTwelveSymbolsEvenWhenTheChecksumFails`; what
    is unseen is whether the disabled state reads as disabled); and a failure message renders
    in the red slot and
    **wraps** rather than truncating, which is what
    `.fixedSize(horizontal: false, vertical: true)` is there for.
13. **Burn a Mac's three attempts, then type its code once more and read the message.**
    `.wrongCode` says check what you typed; `.attemptsExhausted` says show a new code on the
    Mac. Those send the user in opposite directions, and swapping them spends one of three
    tries teaching them nothing. `FleetModel.message(for:)`'s mapping is now asserted by
    running (`FleetModelTests`), so what this item adds is the half a test cannot reach: that
    the Mac really reports `.attemptsExhausted` at the third failure and that the right string
    arrives on the right screen.
14. **Double-tap Pair, and unpair while a search is running.** `pair(code:)` opens with
    `runner?.cancel()` and `unpair()` cancels and drops the runner. Without both, an orphaned
    `PairingRunner` keeps walking its candidate list and can complete a pairing the user has
    already moved on from — which presents as the app pairing itself to a Mac nobody chose.
    Neither the compiler nor the unit suite covers it, and a regression is silent.
15. **Watch a real `_flightdeck-pair._tcp` browse from the phone**, including the local-network
    permission prompt on first use. `PairingRunner`'s candidate walk is covered against real
    sockets on macOS; the browse has never run on iOS, where that prompt is a gate the Mac side
    does not have. Note what a declined prompt looks like: no results, so `.noMacsFound`, so
    "Can't find that Mac on this network. Scan the QR code instead." — the same message an
    unarmed Mac produces. If this checklist ever finds a user stuck there, the prompt is the
    first thing to check, not the code.
16. **Review and release a real plan from the phone.** Needs a Mac in review with a plan whose
    task has drifted since triage (claim a task with `br` after triage). Offscreen renders cannot
    show the alert, the swipe or the sheet, so on the device: the screen shows "Needs a decision"
    with DRIFTED, Confirm and Drop; Release is disabled with the Mac's reason until it is
    decided; swiping a task Drops it ("Also drops N linked items" first when it has some) and
    Undo brings it back; Send Back… takes a note and ticks, and a blank note reads the Mac's
    sentence inline; a drop made on the Mac appears on the phone within a poll; Release shows
    the Mac's confirmation sentence, then "Releasing…" and "Released N tasks." without waiting
    on the ack; with `docs/plans/<slug>/` dirty the red notice shows and Release stays off.
17. **Follow a released plan's live tasks and answer a blocked agent.** Needs a released intake
    whose swarm is running. The phone lists it however long ago it was released; its screen
    keeps "Released N tasks." with the Mac's "Released: …" line, then the same Map and List,
    read-only (no Drop, Undo or Send Back). A task an agent claims turns "in progress" with
    "held by <agent>" within a couple of polls; an agent that says BLOCKED: turns its task
    "Blocked" in red with "N tasks blocked, waiting on you" over the section. Open it: the
    agent's summary, its form, "Anything else" (or "Reply" with no form), and "Send to
    <agent>". Answers survive the screen refreshing; Send types the reply into the agent's tab
    on the Mac and the block clears; a closed tab reads the Mac's sentence in red.

## Lost-message reports

When a message the phone sent goes missing, the phone tells the Mac (`client.lostMessage`; the
mechanism is in ARCHITECTURE.md, "A message that disappears is reported"). Nothing is shown on
the phone: the report is diagnostics, and the outbox row's own failure copy is still what the
reader sees. Logic is covered by `LostMessageReportingTests` (`FD_IOS_ONLY=SessionTimelineLostMessageTests,FleetModelLostMessageTests ./scripts/test-ios.sh`); what no test reaches:

- **A real loss reaches the Mac's log.** Send a message, then kill the Mac app's agent tab
  (or turn the Mac's Wi-Fi off for a minute and send). Within about 30 s to 90 s a line appears
  in `~/Library/Application Support/Flight Deck/lost-messages.jsonl` (the Debug build uses
  `Flight Deck (Debug)`), with the stage, the text preview and the app build.
- **A report made offline is sent on reconnect**, once. Lose a message with the Mac unreachable,
  restore the link, and confirm exactly one line, not one per reconnect.
- **With the `flight-deck` project open on the Mac**, a new claude tab opens in it with the
  report in its first prompt. With no such project open, the line is still written (outcome
  `no-project`).
- **An older Mac** (built before this op) drops the connection on the report; the phone sends at
  most twice and then stops until relaunch.

## The one item on the Mac

**Open Settings → Devices → Pair a Device and look at the sheet in a real Preferences window.**
The sheet asks for **596pt on a 560pt window**. That was measured, not guessed, and it does not
clip: rendered offscreen onto the Preferences window's real 720×560 geometry, AppKit reports
`sheet=(360.0, 596.0)` and draws the Cancel button and the "Only works on this Wi-Fi network."
caption in full, and a deliberately overlong 629pt sheet came back at its full height too. So
the observable outcome here is not "is anything missing" — it is whether a sheet overhanging its
parent by 36pt reads as deliberate or as broken. Nobody has seen it in a real window, only in a
bitmap. The cheapest 40pt, if it reads badly, is the QR at 200pt rather than 240 — which is
also the 40pt the QR work was spent making scannable, so shrink it knowingly.

## The cross-process check, and exactly what it proves

**Run a pairing from a real `FlightDeckMobile` (simulator or device) against a real Flight
Deck on the Mac, using the typed code.** Both apps built from this tree, two processes, a real
network. It is an acceptance criterion for the pairing work, not a unit test — and it stays one
now that `FlightDeckMobileTests` exists, because what it checks is two *processes* agreeing, and
a unit test is one process with no wire in it.

**What it catches: caller-side asymmetry.** The two ends disagreeing about which of them is
the SPAKE2 initiator, about the two names they pass to `SPAKE2Session`, or about the order in
which they assemble the transcript. Those are decisions made in `PairingListener.handle` and
`PairingInitiator.start` — one file each, written by different hands at different times — and
a disagreement in any of them produces confirmations that never match. The Mac then reports
"wrong code" for a correctly typed one and spends an attempt saying so, three times, until the
user is locked out with every log line insisting they made a typo. A cross-process run is a
real check on that.

**What it does NOT catch: a consistent role or name swap inside `SPAKE2Session`.** Both ends
compile the same `FleetKit`, so a swap applied in the wrapper is applied identically on both
sides of the wire and survives a cross-process test exactly as it survives an in-process one.
This was demonstrated rather than argued: two mutants — roles swapped, and the two name
arguments swapped — each passed all seventeen SPAKE2 and `PairingSecrets` tests.

What closes *that* is a second implementation of the **caller**, not a second process.
`SPAKE2SessionTests.testTheWrapperAgreesWithTheRawCAPIAboutRoleAndNameOrder` drives one side
through BoringSSL's raw C API with a literal `spake2_role_alice` and the argument order
`curve25519.h` declares, the other through `SPAKE2Session`, and requires the derived keys to
agree. Both mutants fail it. That is in place, in process, and it is the check that matters
for the wrapper. `docs/FOLLOWUPS.md`'s "Pairing crypto foundation" entry previously claimed
the cross-process run was what closed this gap; that was wrong and is corrected there. Do not
reintroduce the stronger claim here.

**Status: not run.** The phone's own logic is executed now (see "Running the unit suite"), but
nothing on this page is: every checklist item above, and this one, needs a screen, a camera, a
keyboard or a network, and none of those exist in a test process. This item is the one meant to
stop being unrun first.

## The trust model, restated

A code on an unlocked Mac — a QR, or twelve characters typed — a 2-minute window, single use,
and a paired phone is fully privileged until revoked. There is no separate login or permission
tier on top of the TLS-PSK handshake — pairing *is* authorization, in full, forever, until the
Mac deletes that device's slot.

The typed path adds SPAKE2 and a three-guess limit, and adds them for one purpose: to make 55
bits safe to put on a wire. It does not raise this boundary. Anyone who can read the code off
the screen can pair, on either path, which is the same sentence as before.
