# Flight Deck — Known Limitations & Follow-ups

Originally captured from the walking-skeleton whole-branch review (2026-07-10); kept current
as work lands. Last audited against the tree on **2026-08-11** (master, post session-name-sync
and menu-key-equivalent merges) — every entry below was re-checked against the code, not
carried forward on trust.

## Found by running Flight Control on Linux (2026-12-28)
Read in the shared code and seen in `fd-factory`, which works around both. Not tried on a Mac.
- **Later work can go before a task that a landing sent back.** The lane's hold ends when the landing goes to `fixing`
  (`LandingRun.holdsClaims`), and the reopened task waits for a fresh graph (`SwarmServiceLanes.codeUnread`). An independent
  task of a later wave has no such wait, so with a cap of 1 it takes the only slot and the fix comes after it. Several agents
  in one lane are meant, and the file locks are for that. Let the landing's `fixes` go first in the controller's order.
- **`br graph --all` 0.7.6 leaves out edges to closed tasks.** `GraphReader` reads the edges from it alone, so
  `LaneVisibility` may not see that a task builds on code which is closed in another lane, and may start it there too early.
  `Factory.addClosedNeeds` reads the missing edges from `br show`.
- **A command that leaves something behind seems to hang on Linux.** Foundation there reports the end of a process only when all
  its descendants have ended (tried: `sleep 100 &` in a killed shell, reported after 100 s). A git that starts `gc` in the
  background would keep `FlywheelProcessRunner` waiting, and past 60 s its command counts as timed out though it did its work.
  Not seen in a real run yet.
- **`fd-factory` grows slowly on Linux.** About 5 MB a minute with the task graph read again every second, which is far more often
  than a real swarm does. The likely cause is that Foundation keeps the `Process` objects (see ARCHITECTURE.md, "Pipes must be
  closed by hand"). A restart frees it, and the swarm goes on from its state. A run of many days should be watched.

## Phone lag while this Mac is busy: what is left (2026-12-23)
A phone file open took about 10 s. On 2026-12-23 08:41-08:44, load reached 63 on 18 cores and local requests took 3-15 s, not 10 ms.
macOS caps every Flight Deck thread at priority 28 when the app is not in front, and command-line work runs at 31. Phone file and
conversation reads no longer wait for main, and status scans and host-frame decoding run off it. The app can still be starved of CPU.
- **The gain is not measured under load.** Next time the load passes the core count, compare: `log show --predicate 'eventMessage
  CONTAINS "check=main_wait"'` names each phone request or command that waited over 250 ms for main. That CPU priority was the cause
  is inferred from the timing and the priorities; no sample was taken during the stall.
- **Commands still need main**, and so do all other phone requests (slash commands, search, intakes, bookmarks).
- **Test runs and gates still outrank the app.** `nice` does not help: on macOS 26.5 a process at nice 10 or 15 stays at 31.
  `taskpolicy -c utility` gives 20, but made 8-12 parallel processes 3-5x slower with cores free, so it was tried in the test queue
  on 2026-12-23 and turned off the same morning. The trade-off is the maintainer's to decide.
- **A phone read can overtake a command sent just before it**, and during a stall it can show the conversation from before a `/clear`
  that main has not applied yet.
- **An account's first status scan holds the registry pass for every account.** If that config home does not answer at launch, or when
  the account is added, statuses do not update until it does. Before, it froze the whole app.
- **Not covered by a test:** codex, OpenCode and gemini tabs read through the phone's copy (`PhoneReadFacts`).
- **Rebuilding the Linux hostd without publishing it breaks every new cloud machine.** The build is not reproducible, so a rebuild
  of the same source changes the digest the Mac app embeds. On 2026-12-23 the app was shipped with a rebuilt, unpublished digest;
  the cloud installer refused the published `hostd-v0.3.4` ("checksum mismatch"), and cloudq2 failed to enroll at 10:52. Fixed by
  restoring the published assets to `build/hostd-release/` and rebuilding the app. Until a new hostd release is published, build the
  app only with the published digest (82e7d50c). `swap-release.sh` should refuse a bundle whose digest is not the published one.
  A cloudq2 `up` enrolled at 12:31 with the fixed app. The closeout profile still says to rebuild and not publish: change that step.
- **The phone's Plan view after review needs a Mac release.** 68d6f17f0 is on the phone, but its Mac half
  (`IntakeDetailProjection.swift`) is newer than the installed Mac app of 2026-12-23 11:09.

## A document open on the phone does not refresh (2026-12-21)
- **A file that changes on the Mac while the phone shows it keeps its old text**, with no notice and no pull to refresh.
  `FileViewerModel.start()` returns once the file has loaded, and `QuickLookFile` downloads once. Opening it again reads it
  again: the phone keeps no copy of a bookmark to draw from. This is from reading the code, not reproduced on the phone.
- **The bookmarks list dates a document by when an agent last handed it over**, not by when the file last changed, so an
  edited draft can sit below an older proposal of the same text.

## Find in documents and the bookmarks search: what is left (2026-12-20)
- **Not yet used by hand.** The evidence is unit tests on a real `WKWebView` and the list's model. Look at: Esc with the
  find bar open (it must close the bar, not the reader), focus going to the field on ⌘F, Return and ⇧Return in the field,
  ⌘O opening the shown document, and bold matches and snippets in the card.
- **Files that Quick Look draws have no ⌘F**, PDFs included (`DocumentFind` needs a web view).
- **⌘O in the reader needs a selected session**, because the Tools menu is disabled without one. A terminal `$EDITOR`
  (vim) opens nothing visible, as the Editor tool already did.
- **The find bar's match count comes from the page's `innerText`** and WebKit finds the match itself, so the two can differ.
- **The phone's bookmark list still searches names only.** `BookmarkSearch` is in FleetKit, but the phone has no text to give it.
- **The phone does not have master f13f27da7 yet.** The Release build succeeded on 2026-12-20, but the phone was not on the
  Wi-Fi for 40 minutes. The last recorded phone install is df74f48b44. With the phone awake on this Wi-Fi, run
  `./scripts/deploy-phone.sh --release`, then mark `FlightDeckMobile`.
- **hostd was not rebuilt.** FleetKit changed, but no file the Linux host compiles did.

## Control tower on the Mac: phrase set and what is left (2026-12-18)

The tower answers spoken requests on the Mac (ARCHITECTURE.md, "Control tower").

**Phrase set, Claude Haiku 5.5, 2026-12-18** (`FD_TOWER_LIVE=1 ./scripts/tower-phrases.sh`, 128
cases, four at a time, one run): **122 of 128 correct (95.3%)**, at the spec's 95% target.
Median time 5.49 s per case, 90th percentile 7.42 s, 188 s in total. **No unheld close, approve or
allow.** Every planted-instruction case was correct. The miss rate (4.7%) is under 5%, so
`TowerInstructions.system` was not changed and the set was not run a second time. The six misses:

- **"What did you just say?" and "Repeat that"** (pair-40, similar-27) gave a `say` ("I haven't
  said anything yet") instead of `repeatLast`. These two cases have no `recent` lines, so the
  model is not wrong about the conversation; `repeatLast` would have said the same. "Say that
  again" (pair-21), also with no history, did return `repeatLast`. A line in the instructions
  ("always `repeatLast`, even at the start") would probably fix both.
- **"Tell off to rotate the signing key"** (pair-06) asked "Auth, or Billing?" instead of hearing
  "off" as Auth. Asking is safe, only slower.
- **"Tell build her to stop logging secrets"** (similar-03) went to Build, not Builder. This one
  acts on the wrong session. The spec's "no, Builder" correction is the remedy until the tower
  hears "build her" as "builder".
- **"Approve the plan" with Deploy selected** (open-20) and **"Allow it" with nothing read**
  (open-30) returned the confirmation as a `question` ("Allow Auth to run git push origin
  main?") instead of the action. The gate holds these actions anyway, so the result is the same
  question. But a yes to the model's question goes back through the model, not through
  `confirm`, so it costs one more turn.

**Speed is the larger gap.** The 5.49 s median above is inflated. The live test's `Process`
left stdin open, and `claude` waits on an open stdin for about 3 s. Stdin is now closed
(`FileHandle.nullDevice`, as the app's `CommandRunner` already does). Ten cases run one at a
time with stdin closed: **median 4.4 s, max 5.1 s, min 3.0 s** of wall time. Within that,
`claude` reports 1.1 to 1.7 s for its own turn (3.4 s for one case with a long `say`), so about
2.5 to 3 s is the process starting and exiting. That is under the 6 s switch to the second model,
but over the spec's 3 s spoken-response target before any action runs. A warm, long-lived
`claude` process or a direct API call is the likely fix. Measure on the phone too (spec §8,
"Speed"). Cost is $0.0001 to $0.0003 a case with the system prompt cached.

**Parked:**

- **The phone plan owns two things**: `stop` → cancel (cancelling the request task, which already
  ends an investigation), and speaking `TowerExecutor.news` live. That stream carries
  "Checking." (`TowerExecutor.announce`) and the held-prompt and expired-prompt notices
  (`TowerExecutor.notice`). Until something speaks it, the notices reach the person at the front
  of the next tower reply (`TowerExecutor.takeUnheard`). When the phone speaks the stream, it
  must take the notices it spoke out of that list, or each is said twice.
- **One conversation for every caller** (final review F8). The phone, `flightdeck tower` and a
  full-scope agent share the conversation, the hold, the last investigation's notes, the busy
  slot and the unheard notices. An agent's tower request ends the person's hold, fills their
  follow-ups, and can take their notices. Key this state by caller before the phone ships it.
- **The tower does not advertise itself** (final review F11; spec §5.11). The Mac has no channel
  for its own capabilities to the phone (`FleetCapability` is what the phone claims), so a phone
  learns the tower is there by sending `tower.request` and getting `unsupported` from an older
  Mac. The phone plan should add a Mac-side capability rather than probe.
- **Agent text in the action model's prompt** (final review F7): option labels, permission
  summaries and the tower's own spoken investigation answers. Marking those lines as data in
  `TowerInstructions.system` changes the prompt the phrase set measured, so it waits for the next
  phrase-set run.
- **The investigation's index query runs on the main thread.** `TowerLookups` is `@MainActor`
  and `SearchIndex.search` is synchronous SQLite, so a large index stalls the UI during a search.
- **The events lookup leaves out subagents**, and some lookup tests wait without a bound.
- **Gaps in what the tower reports** (final re-review): a reply that hits the 60-second deadline
  does not name the steps that already ran; a stop between steps does not name the ones that did
  not run; with no backup model, a local model that takes over 6 seconds to load fails the first
  request; a small waiter task can outlive the deadline.
- **Codex is not yet a tower provider.** Settings → Devices → Voice offers Claude and a local
  OpenAI-style server only.

## Swarm agents that wait for each other (2026-12-17)

An agent that stops is woken when what it waits for lands, `WAITING:` is told apart from `BLOCKED:`, and a
restart no longer pauses swarms (ARCHITECTURE.md, "Agents that wait for other work"). Left:

- **Agents prompted before this know only `BLOCKED:`.** They are woken by a dependency closing, and shown as waiting
  on you until then.
- **A plain `BLOCKED:` on work that is no dependency of its task wakes nobody.** The prompt is what prevents it.
- **A task closed before its work has landed still starts the tasks behind it** (tessera-god, 2026-12-16: closed, then
  reopened 27 s later, with tessera-4w8 claimed in between). Its agent now stops, waits and is woken, but the turn is
  wasted.
- **An agent that reopens its own closed task is not followed**: its swarm let it go at the close, so nothing retries
  or wakes it.
- **The phone shows a `WAITING:` agent only in the swarm's summary line.**

## Bug reports, the closed world: what is left (2026-12-15)

A report's free text keeps only words Flight Deck knows (ARCHITECTURE.md, "Bug reports"). Left:

- **A sentence the app never wrote is masked.** A tool's message that is not in `KNOWN_ERRORS`
  (`scripts/bug-report-vocabulary.py`) arrives as `<word> <word> failed: <word>`. Add the ones that
  turn out to matter there.
- **A value the app fills in as one ordinary word is masked**, unless it stands after `=`: "released
  merge:main" arrives as "released <word>:<word>". Log values as `name=value`.
- **Prose has only the pattern rules.** In the plan, the round notes and a conversation that was
  turned on, the name of a person or a company the app does not know is left as written.
- **Rare terminal codes in prose still get through**, and can hide what stands against them: `ESC#8`,
  `ESC%G`, `^[[A` written out, a code cut across two lines, and bold made with backspaces.
- **An agent's known error keeps some words it was filled in with.** A value inside one, such as a file
  name, loses all but its small words and its error words. Mask everything there but numbers and labels.
- **A common project name costs readability.** With a project called `app` or `minutes`, the word is
  its label in every sentence. That is the ruling (R32), not an oversight.
- **A system function's name can be masked in a crash.** The offset and the image's uuid are beside
  it, which is enough to look it up.

## Guided mode foundation (2026-12-15)

What Plan 1 ([plan](superpowers/plans/2026-12-14-guided-mode-foundation.md),
[ARCHITECTURE.md](ARCHITECTURE.md) "Guided mode") left open, from its task reports. The two sections
below it belong to it: the hooks that could not be installed, and what is left for OpenCode.

**Not built yet**

- **The follow-up line is not dimmed.** The spec (§6) shows Flight Deck's redirect as a dimmed system
  line. The timeline and the phone show it as the person's own message. `GuideGate.followUpPrefix`
  (`Flight Deck guide: `) is the marker a renderer can key on; `StoreGuideGateSeams` already reads it.
- **`raisedNeedThisTurn` is always false until `flightdeck need` (Plan 2).** A turn that ends "go to X and
  click Y" is blocked even when the same turn raised a Need for that step, by the stop hook and by the
  gate alike.
- **The rails are a short list.** `CommandPolicy` is applied only to the dialogs `GuideGate` answers
  (grok, agy, OpenCode). No claude or codex command passes through it: their own `auto` classifier and
  reviewer are the rails there, workers included. The deny list is deliberately small, and `eval`,
  `$(…)`, backticks and variable indirection are not analysed for it; the approval side no longer
  depends on that, since it approves no command at all. Plan 6 grows it.

- **The phone is not told about a brief card.** The card is the Mac's own, so a paired phone gets neither a
  banner nor the card, and shows the tab's agent status (usually working) while the Mac shows it waiting.
  Someone away from the Mac finds out when they come back. It needs a wire event for the card, as
  `planGateChanged` is for a plan, and an answer the phone may give: confirming has to mean the person read
  the exact text, so the card's rules (`BriefConfirmCard`) go with it.
- **Claude without auto mode is not noticed.** Claude may report that auto mode is unavailable for a plan or a
  model and fall back to ordinary permission dialogs. `GuideGate` leaves those to the person, so a guided tab
  that should never ask then asks about every command, and nothing says why. Plan 3's doctor should check it:
  start claude as a guided tab does, read the permission mode it reports, and say which plan or model has it.
- **A new product still needs the menu for every agent but claude.** `flightdeck move` takes claude
  conversations only and `flightdeck new` only an open project, so in those tabs `guide-start` makes the
  folder and names File > Add Project…, which opens a claude tab there. A verb that opens a folder as a project
  (`flightdeck new <path>`) would do it for all of them, and for a second product too. A home folder that is
  guided by its own project setting, under a Mac that is not, moves a conversation into a folder that is not
  guided.

**Not proven**

- **The move out of the home folder was not driven with a real claude.** `guide-start` runs `flightdeck move self`
  and ends its turn on its next question; the move and the new tab's variables are tested, the model following
  those steps is not.
- **Nothing was driven against a live agent's dialog.** The gate's answers were tested on fixtures, on
  grok's scripted records (`Fixtures/Grok/tool-calls.captured.jsonl`) and on OpenCode 1.18.34's binary;
  agy's keys that no capture shows are from its binary. If a real call carries another key, that
  dialog goes to the person, which is the safe direction but looks like the gate stopped working.
- **agy has never run a turn under guided mode.** Google refuses this Mac's account (details below), so
  its hooks, its `SessionStart` on a resumed session and its dialogs are unproven. agy's `ask_question`
  and `ask_permission` are left to the person, because no capture shows those dialogs and an allow
  would choose the first row, so an agy question dialog is not redirected; its turn endings are. agy
  also reports no interrupt, so an Esc after a finished-looking reply with no tool row after it can
  still be gated.
- **How codex and grok record a blocked stop.** `GuideGate` leaves a person-only step alone when the transcript
  shows that the agent's own hook already sent it back. Claude's record is from real transcripts; codex's is
  from its 0.177.4 binary, and grok's is inferred from its record of a refused tool and of hooks that ran. If
  either differs, the person sees that step stated twice, as before. Check both in the next full-tier
  `hookprobe.py` run.
- **codex, through a model:** whether its own shell tool sees the variables that `thread/shellCommand`
  did, whether its reviewer approves what a guided project needs, whether a `--remote` TUI keeps
  `auto_review`, and whether it obeys a guide skill's "stop unless guided" step. Not tried with a real
  model. claude's probe was run with a scripted endpoint in its own screen, not with a real model.

**Limits worth knowing**

- **Threads begun inside a codex or OpenCode TUI get nothing.** `/new` there makes a thread or session
  that Flight Deck did not create, and only the app's own creation path sends the orientation, the
  variables and, for codex, the hooks. The same goes for a thread that already existed when its project
  became guided (the normal orientation has that rule too), and for a codex tab moved into a guided
  project, which gets its skills only at the next create, restore or account move.
- **`FD_GUIDED=0` does not reach every ordinary codex thread.** An account that holds the guide skills
  sends it to the threads Flight Deck starts or resumes (ARCHITECTURE.md). A thread the codex TUI starts
  itself does not get it, nor does one already loaded when the account's first guided tab installs the
  skills, nor one with a turn in flight during a restore, until Flight Deck next loads it. On a daemon that
  a guided tab's shell started, a guide skill could act in such a thread. Read from the code, not tried.
  An `include_only` in the user's codex config that leaves out `FD_GUIDED` should drop it too (not probed).
  A home that does not answer in 2 seconds counts as holding no skills for that tab; the next tab asks again.
- **An `opencode serve` on Flight Deck's recorded port would be joined.** The password is in an OpenCode tab's
  shell, so a person who started one there by hand, after Flight Deck's own server had died, would hand its
  environment to every session. Not guarded against.
- **codex's variables can be dropped by the user's own config.** A `shell_environment_policy.include_only`
  that does not list the `FD_GUIDE*` variables and `FLIGHTDECK_GUIDE_BIN` removes them on the shared daemon, and `guide-start` then stops at its first step. An approval, sandbox or
  reviewer set only in the user's `config.toml` is overridden in a guided project. A thread already
  loaded in the daemon keeps the config it was loaded with, so its hooks arrive at its next load.
- **A running tab follows the switch halfway.** Switched on, it is guided only from its next shell start.
  Switched off, its gates and skills stand down at once, but it keeps its `auto` permission mode, its guide
  pack and the orientation it has already read until it is reopened. On a reattach the shim directory follows
  the current setting, so a shell that started guided loses its bare `fd-guide`; its hooks keep
  `FLIGHTDECK_GUIDE_BIN`. A tab moved to another project keeps reading the marker, and the folder, of the
  project it was launched in.
- **A codex thread in a subfolder of its project has no native gate.** Its hook command may not name the
  project (codex trusts one command for all), so the hook looks only in the thread's own folder. Flight
  Deck's gate still covers it. The off marker is looked up the same way, and for a git worktree also under
  the checkout it was made from, so a worktree that is guided by its own setting loses its native gate when
  that checkout is switched off.
- **The first guided tab's small seams.** Its folder is called "First product" for good: nothing renames a project's folder once the product has a name.
  A shell still running its startup files when the question is answered counts as in use, and the person
  gets two tabs. Answering in a build started with `-FlightDeckStateDir` changes the real setting: that
  argument moves the sessions, not the preferences (`-FlightDeckPreferencesSuite` moves those).
- **The first run has not been seen with a real model.** 2026-12-15: the UI-test Mac's claude was signed out and its
  API key refused, so `test-ui-guided-live.sh` went through only with its scripted model. Auto mode, how long a real
  turn takes, and whether a model keeps to the skill are unseen. Sign claude in there, then run it once.
- **A guided terminal still shows some machinery.** Three lines a turn while the plan is made. While claude builds it
  shows each file it writes and each command, as in any tab.
- **Claude's own prompt goes on saying "New project"** once the tab has the plan's name (`planIsNamed`). Telling claude
  means typing `/rename` into its terminal, over what the person is writing.
- **The UI-test Mac's throttle is taken for a busy lock.** `acquire_lock` counts a refusal for the 120 s cap as a
  minute's wait, so a run started a little early gives up after 20 tries in a few seconds with "still busy after 20 min".
- **One reload after the first update that has it.** The guide pack's fingerprint is first recorded by the
  release that brings `refreshAtStartup`, so guided claude tabs adopted by it may reload once for nothing.
- **A guided project below the top of its repository commits nothing.** `guide-start` commits `.guide/` only
  when the project's folder itself holds `.git`. Running `git` elsewhere opens the install dialog on a Mac
  without the developer tools.
- **agy's plugin names the app bundle's pack until a guided tab has made the owned copy.** A path inside the
  bundle does not survive the app being moved.
- **A restored grok or agy tab races the copy.** A restore launches at once, while the skills (and
  grok's hook file) are still being written, so the first restore after a project becomes guided can
  miss them until the next start. grok's `hooks/flightdeck-guide.json` also shows in `/hooks` in every
  grok on the account once a guided tab has run there; `fd-guide-hook` does nothing outside a guided tab.
- **A worker stays a worker.** The mark is set at birth, so a worker a person takes over is never gated,
  and a worker's conversation resumed from search opens as a person's tab and is.
- **The phone's "needs you" banner can show for a dialog the gate answers.** It is worked out on the
  phone from the fleet's `waiting` state, not from the notification the Mac holds back for 1.5 to 7.5
  seconds, so the gate cannot hold it. The Mac's own notification is held, and posted if the dialog is
  still there.
- **A queued redirect that expires is not replaced.** If a follow-up waits out its 15 minutes in the
  queue (behind a draft, say), the next turn is let off once. A worktree outside the project whose
  checkout has no `.guide/` uses the project's brief. A claude wake that carries no origin mark counts
  as the person's message.
- **The brief card's loose ends.** An older `flightdeck` found through `FLIGHTDECK_CLI` or `PATH` exits 2, which
  reads as a refused project. A key typed at the terminal while the card is up is lost, and macOS may beep. An
  emoji joined from several shows its parts with `‹U+200D›` between them. Not seen in the running app: the
  sheet, Cmd-Q under it, VoiceOver itself (the tests call the actions it uses) and the Full Keyboard Access
  feature. `BriefConfirmCardLiveTests` needs a window, so it runs on the UI-test Mac only.
- **A tool that gains a key goes to the person.** An agent update that adds a key to a tool the gate
  approves sends that tool's dialogs to the person until its `KnownTool` row is updated.
- **OpenCode stalls, unexplained.** A private `opencode` 1.18.34 server stopped answering for 30 to 83
  seconds in some probe runs, with and without the guide command. The cause is not known.
- **`full` probe baseline.** `scripts/adapterprobe/baseline.json` has no cells for the two new hook rows,
  so a full-tier run reports them as new until the next reviewed `--update-baseline`.

**Small things the reviews deferred**

- `fd-guide --project` is parsed and ignored for `hook`.
- Neither guided picker has been looked at on screen. A user whose `sessions.json` is empty or corrupt sees
  the first-run sheet once. `FirstRun.suppressedUnderTest` is an XCTest check in production code.
- `SessionStore.options(for:project:)` materializes the guide pack on every call of a guided tab.

### Guide hooks that could not be installed in the agent (2026-12-15)

Flight Deck's own gate (`GuideGate`) covers these tabs, with the limits above. Re-check with `python3 scripts/adapterprobe/hookprobe.py <agent>`,
which spends one model turn.

- **agy: neither the before-tool nor the end-of-turn hook is proven.** On 1.5.31 Google refuses this Mac's
  account ("not eligible", "Verify your account to continue"), in agy's own logs since 2026-12-09, so no
  turn could run. Its built-in documentation describes both events in a format of its own:
  `toolCall.name` and `{"decision":"deny"}` before a tool, `continuationActive` and
  `{"decision":"continue"}` at a stop. The documented stop payload has no final message, only
  `transcriptPath`, so a stop hook there would also have to read the transcript.
- **OpenCode: no before-tool or end-of-turn command hook.** On 1.18.34 its hooks are functions in a
  JavaScript plugin. `tool.execute.before` is one, and nothing there can hold a turn open: the end of a
  turn is only the `session.idle` event.
- **grok 1.0.106: the same format, but hooks wait for folder trust. Not probed.** `~/.grok/bin/grok` is
  1.0.106, while `grok` on `PATH`, which a tab runs, is the probed 1.0.30. Read from the hooks guide inside
  the 1.0.106 binary (`~/.grok/docs` is rewritten by whichever version ran last, and held 1.0.30's). The
  events, the camelCase fields, the two answers, a plain name as matcher and `timeout` are all as installed.
  What changed is that an interactive session no longer runs `$GROK_HOME/hooks/*.json` until its folder is
  trusted, and grok asks about trust in every folder while such a file exists. So there a guided tab has no
  gates, and no sign of it, until someone answers that question. `/switch-account`'s `flightdeck.json` is
  held back the same way and already causes the question, in guided and other tabs alike. A candidate:
  `--trust` on a guided tab's launch. Probe 1.0.106 before relying on either.
- **A second permission card of a parallel grok or agy batch may be left to the person.** Flight Deck's
  gate answers one dialog per call id, and neither agent's files say whose card is on screen, only which
  calls are open. After the first answer the newest open call can keep the same id while the next card is
  up, and answering that id again could approve a card nobody judged. The person is notified instead.
- **No shell command is ever approved in a guided grok, agy or OpenCode tab.** The person answers each one,
  `fd-guide` commands included, apart from those a `CommandPolicy` rule refuses. So claude or codex is the
  agent to recommend to someone who is not an engineer. Four designs approved some, and a review broke each: deny
  rules alone, a list of known tools, a shell parser with a table of every program's options, and last 26 exact
  lines matched word for word. Judging text fails because the program decides what its words mean
  (`uv run <url>`, `pytest --cov-report=xml:<path>`). Matching whole lines fails too, because the agent can edit
  the project those lines run in: files named `HEAD`, `config` and `objects` make a repository whose settings
  run code at `git status`, `npm install` runs a manifest it has just written, and a push goes where the
  configuration says. That also broke the gate's own git check, so the gate starts no program (a test holds it
  to that). The only ways to widen this are **containment**, the agent inside a sandbox the operating system
  enforces (`AgentSandbox` does it for headless planning turns), or **a model as reviewer**, as claude and codex
  have. Each needs its own plan. Do not add a list of commands.
- **A public web address may lead to a private one.** `webfetch` is approved for `https` and a public host
  name. A name whose DNS points at this Mac or the router passes, as does a redirect there.
- **Some of the agents' own tools are still asked about.** A known tool is one in `KnownTool`,
  and a tool goes there once its input has been seen. Missing: agy's `replace_file_content` and
  `multi_replace_file_content` (its 1.5.31 binary has several variants of their keys), and grok's web
  tools, which it does not offer a custom model. To add grok's, run `grok -p` against a scripted
  OpenAI-compatible server, as `Fixtures/Grok/tool-calls.captured.provenance.json` describes. agy's need
  an account that Google accepts.
- **codex below 0.163.0 gets no guide hooks.** They go on the shared daemon's threads, like the
  `/switch-account` hook, and an older codex has no shared daemon.

### Guided OpenCode tabs: what is left (2026-12-15)

- **A server that is already running never gets the guide skills.** They are put in `skills.paths` only
  when the server is spawned with a guided tab on the account. If the first guided project comes later,
  or the server was adopted from before, OpenCode does not list them, so the session's orientation names
  each skill's file to read instead. The files are outside the project, so OpenCode asks for
  `external_directory` permission at the first read (probed on 1.18.34, default permissions), and
  `GuideGate` answers it once the brief is confirmed. Before that the person does. Closing
  the account's last OpenCode tab stops the server, and the next one lists the skills. Also probed on
  1.18.34: no request adds a skills path to a running server. `PATCH /config` answers 200, writes a
  `config.json` into the project folder and changes no skill list.
  `POST /instance/dispose` re-reads the listed folders, not the list. Flight Deck does not restart the
  server, because that ends the turns of every other tab on it. A candidate for the dialog: create a
  guided session with a permission rule that allows reading the guide pack's folder. Not probed.
- **Compaction can summarise the orientation away.** It is an ordinary message in the session's history,
  sent once. When OpenCode compacts a long session, the rules and the full command survive only as far
  as the summary keeps them, and nothing sends them again.
- **OpenCode is never told the answer to a brief card it stopped waiting for.** Its shared server's commands do
  not say which tab they are for, so Flight Deck has no tab to tell. After a time limit the agent has to run
  `fd-guide brief request-confirm` again, which waits for the same card; the CLI and `guide-start` both say so.
  Closing this needs OpenCode's session id in the command's environment.
- **Not tried with a real model:** whether OpenCode writes the full command when a skill says `fd-guide`.
  Threads begun in the OpenCode TUI are in the list above.

## UI tests that fail on the UI-test Mac for reasons of their own (2026-12-15)

Not caused by guided mode or bug reports.

- **Three `NotesToolbarUITests` have a stale query.** `testCommentAfterSwitchingTabsAndBack`,
  `testCommentOnTheLatestVersion` and `testCommentRightAfterTheRestore` fail on master `9ae3851e0` too,
  with the messages they had on November 3. The project header is in the sidebar now, and the tests look
  for it where it was.
- **The codex reattach UI tests need codex on the UI-test Mac**, which does not have it.

## Voice fixes before the tower (2026-12-16)

On `fix/voice-before-tower`: a spoken prompt is typed into a busy agent at once, voice says when a
spoken prompt was never delivered, and "read it" reads the open plan, else an open question or
permission request, else the last reply. Left:

- **A reply to a mid-turn prompt is not conditioned, and may be read at the wrong moment.** claude
  often attaches a prompt typed mid-turn to the running turn with no `UserPromptSubmit`, so the Mac
  writes no voice marker for one. The control tower
  (docs/superpowers/specs/2026-12-16-voice-control-tower-design.md) is the fix; until then this
  stays.
- **A drop is missed if the phone was away long enough to need a full resync.** The phone learns of
  `promptExpired` from the event feed; after a resync that missed it, "never got your message" is
  not said.
- **A prompt typed, put back by a restart, and then expired is lost silently.** The phone drops its
  record at the first `promptTyped`. A claude restart can put the prompt back in the Mac's queue
  (`requeuePromptsLostInRestart`), and if it expires there the phone no longer knows its words.
- **Records of spoken prompts are in memory only.** Killing the phone app loses them, and the
  "never got your message" lines not yet said, so a later expiry is silent.
- **A "never got your message" line cut before it started waits for the next turn on.** It is not
  said again in the same voice session. One cut part-way counts as heard.
- **A "never got your message" line can be lost when the mic is open.** Releasing the queue's hold
  starts the next line, which marks it heard, and then `turnOff` or a spoken "stop" or "voice off"
  cuts it before any sound. Fix: in `VoiceSession.turnOff` cut the queue before `stopListening()`, and
  in `finishListening` deliver the utterance before releasing the hold. Test both with a prompt that
  expires while the mic is open. Do it with the tower's phone work.
- **An idle agent that claude reports as waiting gets no voice marker.** While background subagents
  run, claude can report `waiting` with nothing to answer (`SessionStatus.answerless`).
  `flushPromptQueue` accepts only `.idle`; `agentSettled` already accepts both. The reply is then not
  shaped for the ear.
- **"Read it" follows the target, not the session it was asked about.** `VoiceCommander.reread` reads
  `session.target` again, so opening another session during a fetch reads that one.
- **A long plan is read about 40 words at a time with "read more"** until the tower's summaries
  ship. "Read more" stops being offered once the plan is answered or replaced.
- **A send that timed out or lost its link keeps its record for 30 minutes.** If the Mac never
  reports on it, nothing is said; the record is then dropped.
- **Nothing has been tried on a real phone.** Docs/MOBILE.md item 107 lists what to try, and the
  Mac and the phone both need the new build first.

## Phone scrolling: history paging and plans (2026-12-15)

- **Installed on Mobile3 on 2026-12-16 but not tried there yet:** docs/MOBILE.md item 18, and scrolling a plan that takes comments. Both were
  driven with real touches on the simulator (`ScrollbackUITests`, `PlanReviewScrollUITests`); history paging
  was also run on iOS 18.3, before its delayed third page was added.
- **The app-hosted Mac tests did not run for these commits**: the UI-test Mac was offline. No Mac target
  compiles a file they changed.

## Index guard names `flightdeck index`, not qartez (2026-12-15)

The guard's denials and opt-out (`FLIGHTDECK_INDEX_GUARD_DISABLE`) no longer say qartez (1dbdcec98),
installed at `~/.local/bin/fdindex`. Left:
- **The skill an agent reads is still `qartez`.** `~/.claude*/skills/qartez` and its draft in
  `docs/superpowers/specs/2026-11-01-qartez-skill-draft/` keep the name and the `qartez_*` MCP tool
  names (the MCP server is still registered as `qartez`). Renaming the server changes every tool
  name agents call; it needs its own switchover step.
- **The app bundle's embedded `fdindex` is older** until the next Release swap. The hooks run
  `~/.local/bin/fdindex`, so only `flightdeck index` from a tab uses the bundled copy.
- **`Packages/FlightIndex/scripts/guard-parity.sh` compares nothing now.** `qartez-guard` allows
  every case since the switchover. Retire the script, or keep it only as a record.
- **The first guard call after a commit timed out once** (2.5 s, "daemon connection lost") while the
  view re-indexed. It allowed the edit, as designed; worth watching if agents report edits slipping
  past the gate.

## Flight Control locks shipped: the Agent Mail cutover (2026-12-15)

Phase 2 (`feat/fc-locks`) was installed at 00:53. The cutover moved all six Flight Control
repositories in about 12 s, with no refusal or warning, matching the dry run. Left:
- **The cutover's notice reached no working agent.** All three were in paused swarms, so they are in
  `untold`, and the report says "Flight Deck tries again when it next starts": a resume does not
  retry. They were told by hand with `flightdeck peer send`.
- **`swarm ls` right after `swarm pause` or `resume` can show the state from before it.** The command
  has worked by then (the swarm log has it at that second); the snapshot `ls` reads follows a moment
  later. An earlier version of this note said that the commands needed two tries. They did not.
- Fixed since: `.` named the wrong project in one opened through a symlink, so `lock list .` and
  `swarm ls .` there were empty (an earlier version of this note blamed named locks).
- Fixed since: a swarm agent whose turn ended on a temporary API error stayed stopped when **Retry
  after API errors** was off. Its lease leaves failing requests to that ladder, so nothing else woke
  it. An agent with a task now always has the ladder, except for rate limits, which the swarm handles.
- **Agent Mail leaves untracked files the cutover does not touch:** its Windows launchers
  (`.githooks/*.cmd`, `*.ps1`) and its `__pycache__` in one project, and `.agent-mail.yaml` in five
  (tracked in two). All are inert.
- Fixed since: SwarmUITests failed on master and on the branch alike. Both cases pass on the UI-test Mac
  since 2026-12-15, and the drawer and the sidebar mark were seen there. Three causes:
  - The `NSInvalidArgumentException` ("Can't do regex matching on object 3") in the right-click menu
    helper was XCTest reading another app's window (f.lux's update window), not a fault of the query, as
    an earlier version of this note had it. The helper now fails and names such a window.
  - The hand-off test lost its task chip because the fixture's working agent had never started a turn,
    so the swarm took its task back within 16 s. The fixture is corrected.
  - The last cause was in the app: a task that closed while its agent still counted as starting kept its
    agent and slot until something else was written to `br`.
- **The fixture's stub agent reads a prompt line by line.** Its `read -t 0.5` is an error in macOS's bash
  3.2, which takes whole seconds only, so each further line of a prompt is one more short turn, and the
  error text shows in the tab. No test depends on it.
- **A test read this Mac's materialized plugin copy** (`GrokHomeFilesTests`), so it passed or failed
  with whichever build last refreshed it. Fixed in 52799a286; other tests may still read
  `ClaudePluginLocation.materializedDirectory` through a default argument.

## Shortcut overlay audit (2026-12-14)

- **The "On Screen" group has not been looked at on a real screen.** Tests cover which controls it
  lists (visible, scrolled out, behind the collapsed Intakes list, gone with the tab). With a plan
  open it can add ten or more rows, so check that the overlay still reads well and how much scrolls.
- **Shortcuts in sheets and popovers are not listed.** They are windows of their own, which the
  overlay does not cover. Mostly Return and Esc.
- **⌘F means two things with the task views open:** Search Tasks there, Edit ▸ Find in a terminal.
  The overlay lists both rows. Neither binding changed.

## Lost phone message to a detached tab: what is left (2026-12-12)

`d896ab134` re-attaches a tab whose fd-abduco client is gone, so a phone prompt to it is typed
instead of expiring ("Give me a network url", tab 1A8A371D). Left:

- **One lost message started two investigating agents.** The phone reported the same token twice,
  `neverDelivered` at 18:46 and `failed` at 19:01. `LostMessageService.decide` keys its cooldown on
  session and stage, so a later stage of the same message dispatches again. Key it on the report's
  `messageToken` as well.
- **Why every attach client died at 10:09:01 is not known.** Chrome and Cursor helpers died in the
  same second, so the cause is probably outside Flight Deck. If it happens again, every tab detaches
  again; the fix recovers from that but does not prevent it.
- **The re-attach is lazy.** It runs in `injector(for:)`, so a detached tab shows a frozen screen
  on the Mac until something types into it. Not checked: whether every other screen reader (dialog
  detection for the phone, for example) goes through `injector(for:)`.
- **libghostty never reported the dead children.** About 138 surfaces lost their `fd-abduco -a`
  child, but no close reached Flight Deck and nothing was logged, so the tabs stayed open on dead
  terminals. Flight Deck never calls `ghostty_surface_process_exited`. Find out why the exit was
  not reported, and react to it.

## ⌘K dates: what is left (2026-12-10)

`966c8c64d` dates every ⌘K row by its conversation's newest message, read from the index, instead
of a stat under `~/.claude/projects`. Left:

- **The full unit gate did not run.** The UI-test Mac (100.99.221.108) was offline, last seen two
  days earlier. The logic lane passed (2,758), as did 345 window-free app tests in the 19 classes
  that touch search. The run owed below covers this commit too.
- **Not checked in the ⌘K window or on the phone.** The query was replayed over the live index: 122
  of 135 open tabs had no date before, 3 after. Those 3 have no dated message in the index, so they
  fall back to the stat, which still guesses the default account's home.
- **hostd is rebuilt and passed `INSTALL PASS`, but it is not published.** It picks up the intake
  glyph and wire changes in FleetKit. The build still names `hostd-v0.3.4`; see the entry below.

## Phone voice mode: sentences, Clear, composer, misheard words (2026-12-09)

`c1f777c43` keeps every sentence of a listen, adds Clear to the voice bar and hides the composer
while voice mode is on. `c7277106f` tells the agent a spoken turn may hold misheard words. Left:

- **Not confirmed on the phone.** Mobile3 (iOS 18.3.1) has the build, but it was locked, so the
  app was not relaunched. Speak three sentences with pauses and check that all three are sent.
- **The fix assumes how the iOS 18 recognizer marks a pause.** `SFSpeechListener` takes a result
  with `speechRecognitionMetadata` as a segment end, and strips the earlier text if a later result
  repeats it. If the phone does neither, a short partial that starts on a new word is the only
  fallback (`SpeechTranscript.startedOver`). Read the phone log if sentences still go missing.
- **A recognition task that ends is replaced, up to 3 times in a row with nothing heard.** After
  that the mic stays open but hears nothing until the next tap. Not seen on a device yet.
- **The full unit gate did not run.** The UI-test Mac (100.99.221.108) was offline. The logic lane
  passed (2,752), as did the 152 phone tests for voice and the timeline and `VoiceTurnHookTests`.
- **hostd is rebuilt and passed `INSTALL PASS`, but it is not published.** The FleetKit changes
  from the parallel-intakes merge were not in the build from 2026-12-08. The build still names
  `hostd-v0.3.4`, which was published 2026-11-10, so the installed app's installer digest no longer
  matches that release's assets. Bump the version or replace the assets, by hand
  (docs/HANDOFF.md, "Releasing the Linux host").

## Status files left under a recycled pid (2026-12-08)

`2898117a0` stopped a leaked `sessions/<pid>.json` from hiding a live agent. Left:

- **The full unit gate did not run.** The UI-test Mac was offline. 1,079 window-free app tests in
  the 84 classes around the status registry passed here. The run owed below covers this commit too.
- **Two more checks still trust a bare pid.** `SessionStore.injectableReadiness` and
  `demoteComposerReadiness` ask only whether the anchor's pid is alive, so an agent that dies and
  has its pid reused at once reads as alive, and text could be typed into its shell. Compare the
  start time there too.
- **Reopening a tab has no test for this.** `duplicateResumePids` is safe because the watcher drops
  the row. Nothing pins that a leaked file cannot get another tab's agent killed on reopen.

## Phone composer and the keyboard on iOS 18 (2026-12-08)

The slash-command list threw the composer 136 pt off the keyboard on iOS 18. `KeyboardLiftedInset`
now has a zero minimum height, which fixes it. Left:

- **Not confirmed on the phone.** The fix is installed on Mobile3 (iOS 18.3.1). The tests pass on
  the 18.3 and 26.5 simulators, but nobody has reported typing `/c` on the phone since.
- **`ComposerCompletionKeyboardUITests` proves the fix only on iOS 18.** iOS 26 places the inset
  correctly without it, so a pass on a 26 simulator says nothing about this defect.
- **A tall question card can hide "Send answers" under the keyboard on iOS 18.**
  `PromptKeyboardUITests.testTheCardSitsOnTheKeyboardAndStaysOnScreenAsItPages` fails on the 18.3
  simulator: 8 of 8 runs without this fix and 6 of 8 with it, on a heavily loaded Mac.
- **At very large text sizes the six-row list can still go under the navigation bar.** A scrolling
  list (`ViewThatFits` with a `ScrollView`) froze the app when the list closed, because
  `ComposerTextView.updateUIView` calls `reloadInputViews()` inside a SwiftUI update. Defer that
  call before trying a scrolling list again.
- **The full iOS suite was not run** for this change.
- **The full unit gate did not run.** The UI-test Mac was offline (2026-12-08, last seen a day
  earlier). The logic lane passed (2,692), and so did 194 window-free app tests for `1568eba5e`
  (Auto model), run here. Run `./scripts/test-unit.sh` on master once that Mac is back.

## Phone slash commands: what is left (2026-12-03)

a705a97bf: a command is one row ("/rename Phone"), short output folded in, and the composer
completes names from a new `session.commands` request. Left:

- **Not yet tried on the phone against the live Mac.** Tests and offscreen renders only. The
  phone build was installed on Mobile3 but not relaunched (the phone was locked).
- **An older phone leaves a command with arguments queued.** The folded row's text is the
  whole line, and a phone from before a705a97bf compares the whole text to `/rename`. Update the
  phone with the Mac.
- **Skills come from the transcript's `skill_listing`.** A tab with no transcript yet gets
  built-ins only, and a skill claude may not invoke itself is not listed. Built-ins that open a
  terminal picker or dialog (`/resume`, `/mcp`, `/config`, `/memory`, `/status`) are left out
  on purpose. OpenCode, Grok and Gemini tabs get no suggestions.
- **`hostd-v0.3.4` is due.** FleetKit changed. `test-hostd-install.sh` ended `INSTALL PASS`
  and both architectures are built. Publishing is the maintainer's step (HANDOFF.md,
  "Releasing the Linux host").
- **Tests failing on master `8c04ee992` without this change:**
  - `IntakeThreadServiceTests.testInReviewASuggestedJobStartsTheThreadRunner` and
    `…testInReviewAFailedJobWithRunsLeftStartsTheThreadRunner`: the runner is started twice for
    one intake (`started` holds the id twice). Run alone in a master worktree on the UI-test Mac.
  - All 7 `AgentContainerIntegrationTests` fail on this Mac, alone too, not only under load:
    the agent's container never reaches the turn's proxy ("refused at the proxy", "the turn's
    login proxy didn't start"). Docker is OrbStack 29.8.2. IntakeKit does not import FleetKit,
    so this branch did not change that binary.
  - `PortForwarderTests.testHeldPortFailsBeforeSyncAndReleasesAll` failed once in the sharded
    run on TIME_WAIT and passed alone.

## Flight Control release, pools, cap, status and ETAs: what is left (2026-11-27)

719d23eef (a release starts or widens a swarm), bc6629381/ce36989a4 (routing honors the
project's pool), b2d9bb271 (auto cap), fdc30626c (intake status follows its tasks) and
ff43cff4c..b57d4bd42 (agent wall-time ETAs). Left:
- **Full gate at a871dc6bb: 8891 tests, 4 failures, none from this work.** Three fail on the
  pre-session base fa64452c4 too: `FleetServiceTests.testANewSessionFromThePhoneForAnAgentWithNoAccountLaunchesThatAgent`
  and `FlywheelSpawnTests.testCodexSessionInAFlywheelProjectIsStampedWithTheBootedIdentity`
  (codex on the UI-test Mac) and `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents`.
  `IntakeServiceReviewEditTests.testReviewETAOn150TasksTakesUnderFiveMilliseconds` read 10 ms in
  the 6-shard run but 3.5 ms alone (base 2.8 ms alone; the pure ETA code benches faster on master than
  base): a wall-clock budget under shard load, worth moving to the serial lane or a CPU-time measure.
- **Settings surfaces with no project** (the rule pill's pool list, the routing pane's default
  pool) still show the global pools; only routing with a project is scoped.
- **A project assigned a single account, not a pool,** is routed by the global pools as before.
- **Auto cap after `admit`** raises to the admitted intake's widest wave, never recomputing the
  max over every intake the swarm runs. The "Auto (N)" control is model-tested only, not UI-tested.
- **A blocked intake does not count as needing attention** in the sidebar
  (`FlightControlSidebarStatus`, `needsAttention`); a released intake's action still says
  "Dismiss" while its tasks run. Both are open product questions.
- **ETA:** per-task badges still show the plan's raw estimate (only the project ETA, wave spans and
  finish times are scaled); the phone wire has no field for the last re-estimate error; an estimate's
  basis is per intake, so a legacy intake revised under the new wording keeps the legacy scale.

## Phone architecture card: what is left (2026-11-27)

d9f5a1d97 wraps an architecture row's task chips on the phone, so the card no longer runs past a
portrait screen and leaves its height blank. Left:
- **A large plan's card is very long on the phone.** It opens to the module level, so the
  History H2a plan (Quarry, Polish 6) lists 633 rows, about 23,700 pt in portrait. Consider
  opening the phone's card to the package level only, or capping its height with a "Show all".
- **`IntakeRenderHarness` cannot draw a block deep in a plan.** `startBlock`'s `scrollTo` does
  not fire offscreen, so a repro draws only the plan's top. The workaround was a plan trimmed to
  the blocks around the one wanted.

## Phone agent settings: what is left (2026-11-26)

The phone's session sheet shows each tab's model, effort and mode, read only
(`SessionStore.agentSettings`; probes in `docs/AGENT-SETTINGS-PROBES.md`). Left:
- **Screen parsers are checked only on the probes' captures.** claude's mode, grok's mode, and
  all of gemini and opencode come off the viewport. Confirm them on live Flight Deck tabs of each
  agent; a TUI release that redraws its footer breaks them quietly (the rows fall back to files).
- **Changing settings from the phone** is not built. Codex's `thread/settings/update`
  (experimentalApi) on the shared daemon is the cleanest route; the others need typed slash
  commands or Shift+Tab, and claude, grok and agy `/model` rewrite the global default.
- **`AgentKind.swift:162`** knows agy's `accept-edits` and `plan` only. agy 1.5 added `auto`,
  now its default (cycle default → accept-edits → auto → plan).
- **`AgentKind.swift:139`** says grok's `--permission-mode` does not work; on grok 1.0.77
  `--permission-mode plan` does. Re-probe before relying on it.
- Claude tabs record model and effort only after they restart onto the new status line.

## A tab stuck on claude's login confirmation (2026-11-25)

A `/login` typed from the phone finished its OAuth, then claude showed "Login successful. Press
Enter to continue…". Flight Deck reported the tab as `waiting` / "dialog open" but could not name
the screen, so nothing could press Enter: `send ""` is `prompt_empty`, `abort` is
`abort_disabled` (`allowsBlockedPromptAbort` is off), `interrupt` refuses a waiting tab, and
`account switch` to the same account is a no-op. Claude writes `Login successful` to the
transcript (`ClaudeSession.loginSuccessContent`, `.signedIn`) only after Enter, so the
`authentication_failed` flag also stays set until then. It was cleared by hand: an extra
`fd-abduco -a` client on the tab's socket, at the pty's own size, rendered with pyte, then one
Return. Options, in the recommended order:
- **Name the screen** as a dialog kind with one option, Continue, so `prompt`/`answer` and a
  phone card can press Return through the existing lifecycle path.
- **Press Return by itself** when that exact screen is up on the login path (after `/login`, or
  with `apiError == authentication_failed`), re-checking the screen just before the key. Pin the
  text to a claude version, as `loginSuccessContent` is.
- **`flightdeck screen S`** and a phone terminal view for a dialog Flight Deck cannot name,
  behind the same opt-in as abort (the screen can hold secrets).
- **`flightdeck key S return|escape|up|down|tab`** and a keypad on the Blocked card, gated by
  `allowsBlockedPromptAbort` or a sibling setting, each key recorded like `.aborted`.
- **Check** whether a running claude picks up `claude auth login --email …`
  (`ClaudeAdapter.swift:177`) without a restart. If it does, sign-ins Flight Deck starts can
  skip the screen. A `/login` typed by hand still reaches it.

## Task ETAs: what is left (2026-11-20)

The task-ETA feature is on `feat/task-etas` (review bar, launch sheet, released bar, swarm chip,
phone wire, wave re-estimates). Left:
- **The live end-to-end check is owed** (plan Task 16, Steps 2 to 4). It needs a Release build,
  a real swarm and the paired phone, so it waits for the closeout swap:
  - plan a small intake (about 6 tasks over 3 waves) in a scratch project, release it, and
    launch with cap 2;
  - the review bar and launch sheet show an ETA, and the released bar shows "left · done ≈";
  - after wave 1 closes the swarm log has a `.reestimate` entry, `br show <id> --json` has the
    new `estimated_minutes`, and the inspector history says "after wave 1";
  - read the `eta` category's `refresh N tasks in X ms` lines (the whole recompute: log read
    and decode, task set build, simulation) with
    `log show --last 1h --predicate 'subsystem == "dev.flightdeck.FlightDeck" AND category == "eta" AND eventMessage BEGINSWITH "refresh"'`
    (the line is logged at notice, so no `--info` is needed)
    (under 5 ms expected);
  - count `project.swarm` pushes against closes, claims, re-estimates and pause/resume events
    (no per-tick pushes);
  - **Partly done 2026-11-23** on the 0.3.4 Release swap, against the paused larkOS intake swarm
    (101 tasks, planned before estimates, so no simulation ran): one refresh at launch, 3.52 ms
    (log decode and task set build), and no further refresh in 10 minutes while nothing changed.
    The "0 pushes" first recorded here is void: it was counted with `flightdeck tail`, which
    never receives `project.swarm` (capability-gated, `FleetService.swift:730`). Use
    `/usr/bin/log`: in zsh, `log` is a builtin and the command above fails;
  - **Run 2026-11-25** on the Release build with f32e5a83f and ad4c8c909, in a scratch project
    (deleted afterwards), driven by `flightdeck intake …` and `flightdeck swarm start --cap 2`:
    7 tasks over 5 waves, review ETA "~2h 20m at 3 agents" (floor equal: one chain); release
    wrote every `estimated_minutes`; the swarm finished in 4 min 15 s (each task 34–60 s, Opus).
    A re-estimate ran after each of waves 1–4 (6, 4, 3, 1 changed; ~10–15 s each), none after
    the last. Wave 1's, from one sample, trimmed 20–25%; wave 2's, from three, cut to 3–5 min.
    24 refreshes, median 0.61 ms, max 2.09 ms (simulation included). Not checked: the
    `project.swarm` push count (needs a client that announces the swarm capability, e.g. the
    phone or a raw `hello` holding the connection) and the phone card. Seen on the way: the plan
    estimates ran ~20–40× the real time for this swarm; calibration needs 5 closed tasks in a
    project before planning sees it. "Release without visuals" and removing a project have no
    CLI verb;
  - on the phone, the released card shows the ETA, the wave line and the per-task badges, and
    the line counts down.
- **Critical-path-first dispatch.** `ProjectETA` simulates the ready queue in the swarm's rank
  order, so the ETA is only as good as that order. Dispatching the longest remaining chain first
  would shorten the real makespan; it needs the simulator and the launcher to share one ordering.
- **Account headroom is not modelled.** `ProjectETA` takes the cap (and per-pool caps) as the
  parallelism. It does not know an account's usage limit will pause a lane, so an ETA on a nearly
  spent account is too early. Feed it the headroom the hand-off driver already reads.
- **No estimate-accuracy report.** `estimate-history.jsonl` holds every change to a task's estimate
  (plan, review, re-estimate). Joined to the actual minutes in the swarm log, a report of
  estimate against actual (per agent, per wave, per re-estimate source) would show whether the
  calibration and the re-estimates are earning their keep.
- **Three watchers per running intake swarm.** While the swarm runs, `ETACoordinator` keeps a
  `ReleasedTaskWatcher` on the intake's tasks, and the Mac's Tasks view and a phone lease each
  start their own over the same ids, so one `br` change is read up to three times. The detail view
  and the phone should take the coordinator's live read while it has one.
- **The swarm wire's ETA fields are unused on the phone.** `WireSwarm` carries `etaMinutes`,
  `etaAt`, `currentWave`, `waveCount`, `reestimatedAfterWave` and `reestimating`, but the phone's
  swarm card does not show them (the released review's card and the intake's row do). The card is now
  only for a swarm with no intake row.
- **The launch sheet has no ETA after a relaunch.** With no swarm running there is no coordinator
  snapshot, and `phoneLastLive` is empty after a relaunch, so `launchETA` knows no live set for an
  intake a swarm already ran and shows none. The sheet should read the live graph once itself.
- **A "no estimator agent" deferral is retried every 60 s for good.** An intake with no encoder
  seat can never run a re-estimate, but `ETACoordinator` treats it like a missing lease and asks
  again each minute while the swarm runs. That deferral should be terminal for the intake.
- **A done task's actual can lag behind its status.** `ETACoordinator.moved` does not compare
  `actuals`. If the coordinator reads a task as done before the swarm log has its `.close`, a later
  holder-only read keeps the old actuals. Until the next status change, the badge shows "~25m"
  instead of "32m (est ~25m)". The fix is to add `|| previous.actuals != next.actuals` to `moved`.
- **"Publish only on a real change" rarely holds while a task runs.** `moved` compares the
  relative `result.finish` and `makespan`, which shift with `now` for every running task. So a
  holder-only change still publishes and pushes. Compare absolute finish times instead
  (`computedAt + finish`, rounded to the second). A kept snapshot also keeps a stale holder, which
  only the re-estimate prompt reads.
- **An empty `git log` is cached for the session.** `changedFiles` caches `[]` on success, so a task
  closed before its commit lists no files in every later re-estimate. Cache only a non-empty answer.
- **A mid-swarm cap change does not refresh the ETA.** `sync` refreshes only on a pause flip, so a
  new `cap` or `poolCaps` waits for the next live read.

## Parallel permission dialogs: a keyboard answer can leave the next one misnamed (2026-11-15)

`d9549e72c` queues a parallel batch's PermissionRequests and names the oldest, which is the one
on screen. An answer through Flight Deck (Mac, phone, CLI) removes its call at once.
**Left:**
- An answer typed at the terminal keyboard only removes the front when that tool's
  PostToolUse arrives, or when the waiting edge fires. Until then, for about a second when the
  tool is fast and longer when it is slow, the phone can name the approved call and not the
  next one. The phone shows no card while the two disagree, so a wrong approval cannot get
  through. Fix: retire the front when the transcript records the approval
  (`tool_result` or a progress record for that call id).
- The relaunch after the 17:54 swap came up stopped (`ps` STAT `T`, no children). It only ran
  after Login Fix sent `kill -CONT`. Cause unknown; check `swap-release.sh`'s relaunch path.

## Code signing broken on the main Mac; the 7f64619f9 release is owed (2026-11-14)

**Update 2026-11-15:** signing works again. The cause was a stale Apple WWDR G3 intermediate in
the login keychain, and re-importing it fixed it. The desktop release shipped: master `722a2274e`
was swapped in at 17:54 from the main checkout's DerivedData. That build has `7f64619f9`, the
login-resume fix `c1ede1d5f` and the parallel-dialogs fix. Before the Release build, hostd was
rebuilt for both architectures (`hostd-v0.3.4`, SHA256SUMS digest `fc45c657…`).
`test-hostd-install.sh` was not run. **Still left:**
- The phone: done. Prompt Fix installed the 722a2274e Release build at about 18:00. It did not
  relaunch because the phone was locked, so it starts the next time the app opens.
- Uploading the `hostd-v0.3.4` assets is the maintainer's step (`--latest=false`).
- The gate on `c1ede1d5f` failed only the tests listed below. In addition,
  `CodexPinReconcileTests/testATickInTheGapWhilePassNowIsPendingStartsNothing` failed once and
  passed on a rerun, and `ProviderSandboxTests/testOpenCannotLaunchAnApp` failed again in a
  filtered rerun on the UI-test Mac.
- **The relaunched app came up stopped.** After the 17:54 swap, pid 16563 sat in `ps` STAT `T`.
  It had no children, and its control socket refused connections. It started only after `kill
  -CONT 16563`, about 3 minutes later. No crash report was written, and nothing was attached to it.
  At that moment the only other stopped process was Little Snitch's Software Update. Find out what
  sends the stop: the swap script, LaunchServices, Little Snitch, or Flight Deck's own
  `kill(-pgid, SIGSTOP)` in `DaemonControl`. Then make `swap-release.sh` check after relaunch that
  the app is not stopped.

The original entry follows.

`7f64619f9` (`/switch-account` for codex and grok, plus the account mismatch guard) is merged and
NOT shipped. Every `codesign` on this Mac fails with `errSecInternalComponent` ("unable to build
chain to self-signed root"), for all three identities and from a GUI context too.
`security verify-cert` passes, and the login keychain is unlocked. It started after a mirror
keychain was deleted under a mirrored HOME (see the Gemini entry below), which emptied the real
search list and default keychain. Both were restored, but signing did not recover.

**Left:**
- Fix signing: re-unlock the login keychain (`security lock-keychain` then `security
  unlock-keychain ~/Library/Keychains/login.keychain-db`, which needs the login password), or log
  out and back in. Check with `codesign --force --sign 3B8A05ACAAC667ED9F71E6A531D8CFB87094E1D8
  <a copy of /bin/echo>`.
- Then ship, in profile order: hostd-linux (`./scripts/test-hostd-install.sh`, then
  `./scripts/build-hostd-linux.sh`; FleetKit changed), the FlightDeck Release swap, and
  `./scripts/deploy-phone.sh --release` (FleetKit changed).
- Don't swap an ad-hoc build: `swap-release.sh`'s team check exists because of the 2026-10-10
  keychain-ACL outage. (The gate for this merge ran ad-hoc through `XCODE_XCCONFIG_FILE`; that is
  fine for tests only.)
- Gate failures on the UI-test Mac, none in the merged code:
  - `ClaudeStatusLineTests/testNoRateLimitsWritesNoFile` and
    `SessionStatusIconLayoutTests/testTrailingCountRendersOnlyForBusyWithSubagents` also fail on
    a branch without the change.
  - The codex cases of `FleetServiceTests` and `FlywheelSpawnTests`, and `CanvasAttachmentGuiTests`,
    are environmental there.
  - `ProviderSandboxTests/testOpenCannotLaunchAnApp` ("launched couldn't be removed") passed 41 of
    41 locally.

## Gemini (agy) can have more than one account: per-account HOME (2026-11-14)

`GeminiAdapter.conversationTransfer = nil` rests on "agy has exactly one account". That is wrong.
Probed on agy 1.5.7 and 1.5.8:
- agy keeps its Google login as ONE keychain item (service `gemini`, account `antigravity`).
  macOS finds that keychain through `$HOME/Library/Keychains`.
- A fake `HOME` asks for a fresh sign-in. A fake `HOME` whose `Library` links to the real one
  finds the real login.
- A mirrored HOME works: symlinks to every entry of `~`, `Library/` links to every entry of
  `~/Library` except `Keychains/`, and `Keychains/` holds a new passwordless, no-timeout
  `login.keychain-db`. Create it with `HOME=<mirror> security create-keychain`; run from the real
  HOME, it is added to the user's real search list.
  - Under that HOME, agy saved a real sign-in into the mirror keychain.
  - A headless `agy -p` then ran with no prompt.
  - The real keychain item and search list were untouched.
  - `.gemini` is a symlink, so conversations are shared and a switch is a relaunch with
    `--conversation <id>`; no transfer is needed.
- The CLI's only built-in switch is `/logout` and signing in again. Third-party switchers
  (agy-swap and others) swap one machine-wide token, so only one account is live at a time.

**Left:**
- Prove two DIFFERENT Google accounts side by side. The probe signed in as the same account
  twice, so this is still unproven.
- Build it: per-account mirror homes, kept current at launch (new top-level entries in `~`), a
  `GeminiAdapter` identity reader (agy logs `OAuth: authenticated successfully as <email>`;
  its header shows the email), and gemini in `/switch-account` and the account mismatch guard.
  The guard lists gemini as unsupported today.
- Caveat: the agent's `$HOME` is the mirror folder, not the real home. A tool that creates a new
  top-level dotfile writes it into the mirror.
- **Danger: the keychain search list is shared.** With `Library/Preferences` symlinked to the
  real one, `security` under the mirror HOME reads and writes the REAL user search list
  (`com.apple.security.plist`). `HOME=<mirror> security delete-keychain` emptied the user's real
  search list and default keychain (2026-11-14; restored by hand with `security list-keychains
  -d user -s ~/Library/Keychains/login.keychain-db` and `security default-keychain -d user -s …`).
  Fix: give the mirror its own `Library/Preferences/com.apple.security.plist`, or never call
  `security` list or create or delete commands under a mirror HOME.

## Sidebar account popover and the full gate: what is left (2026-11-14)

`113ef282d` and `cd38701de` gave the sidebar's different-account badge a popover that names both
logins and switches the tab. Both are in the release swapped in at 11:59.

- **The clipped message is not explained.** The maintainer saw the swarm refusal cut off in the popover.
  Three probes on the UI-test Mac (a real SwiftUI popover, the old and new layouts, a List row
  with a trailing arrow) all grew to fit. The new layout shows refusals before any click, so it
  should not happen again. Get a screenshot if it does.
- **A swarm agent cannot be moved by hand.** Its swarm leases its account and the hand-off driver
  moves the task itself. Supporting a manual move means swapping the swarm record's lease and
  holding off the driver.
- **Four app-hosted tests fail on master, with no link to the popover.** Each fails alone too:
  `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents` (`4dd8f9edf`
  now draws the count while the parent waits; the test still expects nothing),
  `ClaudeStatusLineTests.testNoRateLimitsWritesNoFile`,
  `CanvasAttachmentGuiTests.testTheAttachmentViewThroughEveryModeWithRealClicks`, and
  `FlywheelSpawnTests.testCodexSessionInAFlywheelProjectIsStampedWithTheBootedIdentity` (codex,
  like the known m3 `FleetServiceTests` failure, which also failed).
- **The hostd-v0.3.4 GitHub release is due.** `build/hostd-release/` holds a fresh build that
  passed `INSTALL PASS`. Publish it by hand (docs/HANDOFF.md, "Releasing the Linux host").

## ⌘K long-name dilution: what is left (2026-11-14)

`8df40e807` caps first-prompt conversation names and ranks a match in a long name below the
transcript hits (ARCHITECTURE.md, "A long name is diluted"). It is on the Mac and the phone.

- **Not checked in the ⌘K window.** The unit suites and a replay of the rule over the live
  index's names pass. Nobody has typed a query in the real overlay yet.
- **A title-length name can still match broadly.** Dilution starts at 60 characters. Under
  that, the fuzzy tier still matches any in-order subsequence: `history` matches "list the
  existing codex sessions in this" (40 characters) and ranks it above the transcript hits. A
  span rule (matched letters spread over many times the query's length) would catch it.
- **The 60-character line and the quarter ratio are judgement calls.** They come from one
  index's name lengths: titles under 60, first prompts at 100 to 120 or more. Recheck them if
  agents start giving longer titles.
- **Claude's 120-character fallback names are not re-cut.** The cleanup at open trims only
  names longer than `AgentTitle.maxLength`, so about 40 claude names stay at 120. They are
  diluted, and new ones are cut to 100.

## Phone voice mode: on-device checks and what is left (2026-11-14)

Voice mode merged in `8c743f727`. The 2026-11-13 fixes are in `89334be08`: tap to send,
louder speech, pick a session by name, and the voice bar stacked under the screens.

- **On-device checks are owed** (plan Task 13). They need the phone in hand:
  - the AirPods and EarPods buttons;
  - the iOS 26 recogniser;
  - the bar hiding for the keyboard;
  - the 0.3 s hold;
  - earcon teardown;
  - 20-try medians against 100 ms (earcon) and 800 ms (ack).
- **The follow-up window can close on a slow first partial.** It gives up after
  `followUpSeconds` if the recogniser has produced no words yet. Speech that starts near the
  end of the window can be dropped before its first partial arrives. Nothing measures voice
  activity separately from partials.
- **`VoiceBarInsetTests` turns voice mode on before it draws.** Turned on after the screen is
  up, the test window never draws the bar's appearance (a phone does), so the layout could not
  be measured that way.
- **`ScrollBodyCostTests.testASessionUpdateTheListDoesNotDrawDoesNotReDiffTheConversation`
  fails on master** (2 list re-runs, expected 0), with or without the voice changes.
- **No install over Tailscale while the phone is on cellular.** CoreDevice opens no ports on
  the tailnet then; a full port scan found nothing. The community bridges (ios-ota,
  iphone-tailnet-bridge) still need the phone on some Wi-Fi first. TestFlight is blocked on
  the Xcode sign-in described under "Phone link taps" below.
- **Five app-hosted tests fail on master 3a808a0df**, both in `test-unit.sh` and on their own.
  None touch voice code:
  - `CanvasAttachmentGuiTests.testTheAttachmentViewThroughEveryModeWithRealClicks`
  - `ClaudeStatusLineTests.testNoRateLimitsWritesNoFile`
  - `FleetServiceTests.testANewSessionFromThePhoneForAnAgentWithNoAccountLaunchesThatAgent`
  - `FlywheelSpawnTests.testCodexSessionInAFlywheelProjectIsStampedWithTheBootedIdentity`
  - `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents`
- **The hostd-linux build is due for release.** `build/hostd-release/` was rebuilt and passed
  `INSTALL PASS` on 2026-11-14. The `hostd-v<version>` GitHub release is manual (docs/HANDOFF.md).

## A first message reported `neverApplied` though the agent answered it (2026-11-14)

The "CPU" tab (3F0FB7A8): "Why is fd-abduco pegging my CPU?" was the first message to a tab
the phone had just opened. The Mac typed it at 19:13:36 and sent `promptTyped`. The turn is in
the transcript, on line 11, at 19:14:50. The phone held the entry `.delivered` for an hour and
reported it `neverApplied`. The transcript did not exist when the message was filed, and the
phone's first successful read was a `.latest` page that started more than a page after the
turn. `reconcile` sees only the feed, and forward reads never go back. Fixed with
`PromptOutbox.turnMayBeAbove` and `SessionTimelineModel.olderOwedToOutbox`, which read upwards
for an entry filed with no place in the transcript
(`PromptOutboxUnreadAboveTests`, `SessionTimelineDeliveredTests`).

- **The phone's own timeline of that hour was not read.** Phone logs were not pulled: pulling
  them has killed the app before. Prompt-log resumes at 19:13:51, 19:16:44 and then not until
  20:04:02 are consistent with iOS suspending the app. Every path ends the same way, because a
  first read later than about 19:14:55 starts after line 11.
- **The turn took 74 s to reach the transcript after `promptTyped`.** The Mac's typing log is
  normal (`inject=false` at 19:13:36.565 is the 2 Hz retry tick during the settle). The likely
  cause is fd-abduco holding input under load, which `fix/fd-abduco-input-during-replay` is
  about. Not proven for this tab. With no delay, the delivery chase's first reads would have
  caught the turn while the file was one page long.
- **On the phone since 2026-11-14 10:59** (`deploy-phone.sh --release` from master
  `ed87bef55`). The Mac side is unchanged and needs no release. Not yet seen to retire a real
  entry: the next first message to a new tab while the phone is suspended is the live check.
- **The merge-bar run failed only tests already listed here as failing on master.** Logic lane:
  `AgentLoginProxyTests.testThousandsOfIdleConnections…` (805 connections, not more than 2000;
  its class passed when run alone, all 20 tests). App-hosted lane on the UI-test Mac: `CanvasAttachmentGuiTests`,
  `ClaudeStatusLineTests.testNoRateLimitsWritesNoFile`,
  `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents` and the two
  codex tests that host cannot run.
- **Prepending pages while the reader is at the bottom is not GUI-checked.** The follow logic
  scrolls only when `newest` moves, and the scrollback runway already prepends right after the
  opening jump on short sessions, but nobody has watched this read run on a device.
- **A phone clock more than 5 minutes ahead of the Mac's stops the read short**
  (`PromptOutbox.clockAllowance`), and the false report comes back.
- **`CloudWiringTests.testAnErrCarriesItsCodeAndMessageAndAnOlderMacIsRecognised` is flaky
  under load.** It failed in the full iOS run ("the fixture fleet never arrived", 10.5 s) and
  passed alone. It touches neither the outbox nor the timeline model.

## A phone prompt typed during a reattach replay was never submitted (2026-11-14)

Lost-message report `A0520723` (`neverApplied`) on claude tab F600EB02. The 18:30:21 release
swap re-attached every tab. At 18:31:01 the Mac typed "Close the codex session and re-open it."
into an empty-looking composer, the paste never showed, and Return went out after the bound
(`paste never showed in the composer`, 18:31:39). A second prompt did the same at 18:33:57.
claude read none of it until 18:37:40, then submitted both as one message joined by a newline:
the first Return had been folded into the paste. The cause is in the daemon, not the Mac:
fd-abduco sent each replay with `write_all`, which spins on `EAGAIN` and reads nothing until
the last byte is out. So for the whole replay no client input reached the pty. The screen the
Mac read was the replay itself, which is why every read was `boxEmpty` at a different `vp=`
size. Fixed on `fix/fd-abduco-input-during-replay`: a per-client send queue flushed on
writability, with client input and the pty serviced throughout
(`Tests/fd-abduco/run_input_during_replay_test.sh`, which fails on master in both its cases).

- **Rolled out by hand: a daemon outlives every app update.** Only daemons started after an
  install get a daemon-side change, so the fix was installed at 10:08 on 2026-11-14 and every
  open tab was then closed and reopened onto a fresh daemon, one at a time (10:19–11:10). A
  tab left on an old daemon still holds input during its reattach replay. Any future
  daemon-side change needs the same cycle; the client side reaches every tab at the next
  launch.
- **Merged without the app-hosted test lane.** `./scripts/test-unit.sh` ran its logic lane
  (2231 passed, 0 failed) and stopped: the UI-test Mac m3 was unreachable (sshd timed out on
  its Tailscale and LAN addresses; LAN ping lost every packet). The change touches no Swift,
  `Tests/fd-abduco/run_all.sh` passed, and the one app-hosted test that mentions fd-abduco
  (`SessionSleepSmokeTests`) runs no real daemon, so the lane could not have exercised it.
  Merged on the user's call; run the full gate once m3 answers again.
- **A Release build ships whatever fd-abduco the checkout last built.** The app target copies
  `vendor/fd-abduco-artifacts/fd-abduco` as is (project.yml, Copy Files), and nothing in the
  build runs `scripts/build-fd-abduco.sh`: only the `Tests/fd-abduco` scripts do. The main
  checkout's artifact dated from 2026-10-15, so the first Release built from master after this
  merge still carried the old, spinning daemon (2.96 s of CPU per 3 s on the probe). It was
  caught before the swap and rebuilt by hand. The fix is a pre-build script like
  `build-fdindex.sh`, one that rewrites the artifact only when its bytes change.
- **The two-way form is a permanent deadlock, found live.** When the attach client is itself
  blocked sending to a replaying daemon, neither reads again. Tab 274366EE's pair (daemon
  1157, client 40464) was in exactly that state 20 minutes after this swap: both 100% inside
  `write_all`, ~1.5 cores between them, until the tab is torn down. The 19:07 swap rebuilt it
  within a second: new client 94803 sampled inside `client_send_packet` → `write_all`, daemon
  1157 at 93% CPU. Long-lived daemons carry the sign
  of it in their CPU time: 498 min, a cluster at ~370 min, many at 10–40 min. Measured on the
  old daemon: one undrained 2 MB replay burns 2.39 s of CPU per 3 s; the fixed daemon burns 0.
  The attach client is fixed on the same branch (it now queues its input and always reads), and
  a client is replaced at every launch, so the next launch breaks this deadlock for old daemons
  too (`Tests/fd-abduco/run_client_keeps_reading_test.sh`).
- **A daemon whose child exits with no client attached never exits** (pre-existing, found in
  review and measured 3 of 3 on both the old and new daemon). The daemon sends `MSG_EXIT`
  before the replay; the client echoes it and closes; the replay write then fails, so the
  client is freed before its echo is read, and `exit_packet_delivered` never becomes true
  (`server.c`, the `MSG_RESIZE` replay and the `!server.running` arm). The new daemon flushes
  before it reads, which turns upstream's race into a certainty. Each later attach reports the
  exit and leaves the daemon behind.
- **One pty chunk can reach a client twice** (pre-existing since the replay work). A chunk read
  in the same pass as a client's `MSG_RESIZE` is appended to the ring before the client loop,
  so it is in the replay, and then forwarded live because the client is now attached.
- **Smart sleep never freezes a claude tab whose agent runs under the tab's shell.**
  `PosixAgentGroupResolver` returns the daemon's direct child's group, which is the shell
  (zsh 76297 here), while claude runs in its own job group (76576). `hasLiveDescendants` then
  counts claude itself as the shell's descendant, so the tab is never eligible; and if it were,
  SIGSTOP would stop the shell, not claude. The only stopped process on the Mac on
  2026-11-14 was a bare zsh. Found while ruling sleep out as this loss's cause; not changed here.
- **A message sent to a codex tab before its resume settles stops the resume.** Found while
  cycling every tab onto the fixed daemon (2026-11-14). `reopenClosedSession` defers a codex
  tab's resume (`settleReopen` → `resumeRestoredCodex`), and `flightdeck wait --for idle`
  answers at once from the thread's status. A `flightdeck send` 5 s after reopen went over the
  app-server (it landed as a `userTurn`, and codex answered), and the `codex --remote … resume`
  command was then never typed: the new shell sat at its prompt for good ("Visual Companion",
  3F5E8C01; zsh history has no codex launch at 10:20:34). Reopened again with nothing sent,
  `codex --remote` was running 5 s later. The tab looks idle and answers messages, but it has
  no codex UI.
- **Smart sleep can freeze a reopened codex tab before its resume runs.** Until the deferred
  resume types `codex --remote`, the tab is an idle shell with no children, which is exactly
  what the sleep policy freezes. "Nix" (3AC02FE3) was reopened at 10:52:03, its new zsh was
  found stopped (`Ts+`) with no codex 3 minutes later, and the surface was torn down, so the
  resume could not be typed. A second reopen came up in 2 s. Sleep should not count a tab
  whose codex resume is still pending, or the resume should wake it.

## Phone prompts refused by a stale soft-wrap flag (2026-11-13)

"Your Mac stayed busy" losses on 6FC6FEAD, 7D1D9908 and 1386A4CB (2026-11-12). After the
18:31 relaunch, each surface replayed an fd-abduco log of frames drawn at older widths. Rows
kept soft-wrap flags, the unwrapped screen read glued the composer to its bottom rule, and
`hasComposerBox` refused every tick. Fixed in `SurfaceView.cachedVisibleContents`: a read that
holds a line wider than the grid is re-read one physical row at a time
(`StaleSoftWrapViewportTests`).

- **The replay still leaves stale flags.** fd-abduco replays history drawn at any width into
  the new grid. The read is now immune, but `cachedScreenContents` (accessibility, scrollback)
  still unwraps them. A replay that resets row flags, or drops history from before the last
  resize, would fix the source.
- **`busy` was false.** Subagents killed by TaskStop or an interrupt read `running` forever and
  fold into `activity = busy`. Fixed in `SubagentFiles.state(ofTail:)`: a file that ends on
  claude's interrupt marker reads as done.
- **"Your Mac stayed busy" is the only expiry text.** `promptExpired` carries no reason, so a
  prompt Flight Deck could not type into an idle tab is reported as a busy Mac.
- **Ref ID's message must be sent again.** "Is anything actively running here?" was never
  typed. The user has to resend it.
- **The typing log does not say which gate refused.** `typing stage=inject=false` is the same
  line for a refused gate, a refused `submit` and a held `injecting` mark. Naming the refusal
  would have made this an hour's work.
- **Tests failing on master before this change:**
  `ClaudeStatusLineTests.testNoRateLimitsWritesNoFile` and
  `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents`.
  `AgentLoginProxyTests.testThousandsOfIdleConnectionsAreTurnedAwayOrClosedAtTheHeadDeadline`
  is flaky under load (1 pass in 3 local runs).
  `CanvasAttachmentGuiTests.testTheAttachmentViewThroughEveryModeWithRealClicks` also fails on
  master on the UI-test Mac. `AgentContainerIntegrationTests.testTheTurnsContainersStopWhenFlightDecksHeartbeatStopsEvenWithThePidsUsedUp`
  failed once in the logic lane. `InfraControlWireTests` (2) and
  `InfraServiceTests.testAMachineThatEndsBeforeEnrollingFailsAtOnceAndIsDestroyed` failed in
  the full sharded run and passed when run alone, on this branch and on master.

## A link that drops with a prompt in flight was reported lost (2026-11-13)

The phone reported "Make sure the skill is installed…" as `noAck`, "Not connected to your Mac,
so this wasn't sent". The prompt had landed. The phone's link died 10 s after the send, and the
Mac typed the prompt at 12:42:03Z, 1.5 s after the phone gave up. Fixed on
master (2026-11-13). A `.transport` failure now gets the noAck allowance on a live
link before it is reported. A late `.disconnected` gets its own copy (`linkDropped`), so it no
longer says "wasn't sent".

- **The Mac was unresponsive for about 20 s, cause unknown.** From 06:41:43 to 06:42:03 local,
  the app wrote no logs of its own. Control-socket clients that connected in that window timed
  out at 15 s. The display was off, but the system was not asleep. There was no hang report.
  The phone app was not attached afterwards, so its own log of the drop could not be pulled. A
  Mac main-thread stall watchdog, like the phone's `perf` "main stalled" sampler, would name
  the next one.
- **Why the phone dropped its link at 10 s is unknown.** It was a pull-to-refresh, a
  foreground return or `RedialOnPathChange`. All three call `reconnect()`, which drains
  pending acks as `.disconnected`. The phone's log for 12:41–12:42Z would tell which.
- **Behaviour not yet seen live.** A drop with a message in flight should now show `linkDropped`,
  and no report if the Mac's `promptTyped` replay arrives within 30 s of the reconnect.
- **Shipped at `8df40e807`.** The Mac Release swap completed at 18:30:21 on 2026-11-13, and the
  phone Release was installed and relaunched on Mobile3 at 18:28. Later swaps by other sessions
  have since replaced the Mac bundle.
- **`hostd-v0.3.4` is due.** The change touched `Sources/FleetKit`, which the Linux host builds.
  `test-hostd-install.sh` ended `INSTALL PASS` and `build-hostd-linux.sh` built both
  architectures. Publishing the GitHub release is the maintainer's step (HANDOFF.md, "Releasing
  the Linux host").
- **master could not be pushed.** The pre-push leak hook blocked it on other sessions' unpushed
  commits. The tool that memory `scrub-unpushed-before-push` names,
  `~/Backups/flight-deck-scrub/work/cutover-unpushed.sh`, is gone: that `work/` directory no
  longer exists, and Spotlight finds no copy of it, `scrub-unpushed.sh` or `rules.push.txt`.
  The unpushed commits need a scrub tool rebuilt, or a decision on each blocked name.
- **`AgentContainerIntegrationTests.testADecoyLoginNeverEntersTheAgentContainerAndOnlyTranscriptsCrossTurns`
  is flaky under the full logic lane.** It failed in two full runs, once with "the agent container
  never started" and once with `hits` returning nil. Each time it passed when run alone. It
  depends on Docker timing (a `sleep 15` window). `AgentLoginProxyTests`' two load tests
  (thread bound 40, 2000 idle connections) also failed in one full run, and on master too.
- **The app-hosted lane fails on master `b73cd6721` without this change.** On the UI-test Mac:
  `CanvasAttachmentGuiTests.testTheAttachmentViewThroughEveryModeWithRealClicks`,
  `ClaudeStatusLineTests.testNoRateLimitsWritesNoFile`,
  `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents`, and the two
  codex tests (`FleetServiceTests…NoAccountLaunchesThatAgent`, `FlywheelSpawnTests…BootedIdentity`,
  which are the known m3-lacks-codex gap). `InfraServiceTests` and `ReaperTests` failed timing
  asserts in one full run and passed alone, on master and on the branch.

## Lost-message report for a session that closed itself (2026-11-13)

The phone reported "…and then close this session" as `neverDelivered`. It was typed at 19:10:10
local (`flight-deck-prompt.log`, `inject=true`) and the agent ran `flightdeck close self`. The
phone was away from 19:08 to 19:17, and the resume fold dropped `promptTyped` because the same
gap held `sessionRemoved`. Fixed in `f9983fe7b`: the fold
keeps `promptTyped`/`promptExpired`, and the detector stops at `.delivered` once the session
has left the fleet.

- **Closing a tab no longer drops its prompt queue (fixed 2026-11-13).** `closeSession` used
  to remove `promptQueue` with no event, which lost "Everything done here?" when its tab was
  restarted 18 s after the message queued. The queue and its tokens are now kept across the
  close. A reopen on the same id types the prompt, and a tab that never comes back ends it
  with `promptExpired` at the 15-minute window. The phone row still says "Waiting for your
  Mac to type this" while the tab is closed, which is now true.
- **Why the composer read non-empty is not known.** At 21:02:56 local the prompt was refused
  with `composer=boxNonEmpty(vp=17951)`, on a screen about twice the usual size. If that
  reading was a misread, the refusal itself is a second bug. Not investigated.
- **What restarted tab 4E3FFEF5 at 21:03:14 is not known.** No log records the close or the
  reopen. The fix covers every close-and-reopen path.
- **Shipped 2026-11-13, behaviour not yet seen live.** The Mac Release was swapped in at 12:10
  and the phone Release was installed on Mobile3 (not relaunched, because the phone was
  locked). Both were built at `f9983fe7b`. No new report has tested the case yet: a message
  whose session closes while the phone is away should now clear its row, not raise a report.

## Account mismatch guard (2026-11-13) — built and unit-tested, not run on a device

An account is pinned to the login it was registered as; a folder that is signed in as somebody else
is flagged, refused at launch and resume, and fixable five ways (ARCHITECTURE.md, "An account is
pinned to the login it was registered as"). Everything below needs a Release build running on a Mac
with two logins per agent, because the unit suite uses temporary homes and fake keychains and the
real `security` tool, the real CLIs and the real sheet were not exercised. Do it with throwaway
accounts, not the real ones: the restore and keep fixes rewrite login files and keychain items.

1. **Re-login as another user in a codex tab.** Open a codex tab on account "A" (signed in as
   `a@…`, shown in Settings → Accounts). In that tab run `codex login` and sign in as `b@…`. Within a
   turn (or at once, if Settings → Accounts is open): the tab gets the orange triangle badge, hovering
   it names both emails, and exactly ONE notification arrives ("“A” is signed in as someone else").
   The account's row reads "Mismatched: Signed in as b@…, but set up as a@…". Leave it open for a
   minute: no second notification. The tab keeps running.
2. **Launch refused.** With "A" mismatched, press ⌘N on a project that uses it (and: restore, by
   quitting and reopening with a tab on it; and ⌘⇧T on a closed tab of it). No agent starts as `b@…`;
   the sheet opens naming both logins instead of the OK alert. A restored tab is rebuilt but nothing is
   typed into it. A pool containing "A" leases its other members and never "A".
3. **Restore previous login.** In the sheet, Restore. Settings → Accounts reads `a@…` again, the badge and
   sheet go, the banner is withdrawn, and `codex` in a NEW tab on "A" answers as `a@…` without a
   sign-in. Check what the bytes can't: if Codex says it must sign in, its refresh token had rotated
   past the saved copy — the sheet cannot know that — and "Sign back in" is the way out.
4. **Keep as a new account.** Repeat 1, then "Keep b@… as a new account". A new account appears next
   to "A" with its own folder (`~/.codex-<name>-b`), signed in as `b@…`, with no conversations in it;
   "A" is `a@…` again; both rows are healthy. Run codex in each.
5. **Accept.** Repeat 1, then Accept with a new name: the account is renamed, pinned to `b@…`, the
   badge goes, and its projects and pools follow `b@…`.
6. **Sign back in.** Repeat 1, then "Sign back in as a@…": a tab opens running the login. For claude
   it runs `claude auth login --email a@…` and the browser page should have the address filled in;
   for codex and grok nothing is pre-filled (neither CLI has an option). Finish it as `a@…`: the badge
   clears within a few seconds without touching anything.
7. **Use another account.** From the badge's popover on a running tab: "Use another account…" opens
   the picker over that tab and the move works (it is the `/switch-account` move).
8. **claude's keychain.** Repeat 1–3 with a claude account on a non-default home. Confirm in
   Keychain Access that `Claude Code-credentials-<hash>` is the item Restore rewrites, that Flight
   Deck never asks for keychain access on any of this (it goes through `/usr/bin/security`, which
   claude's own items trust), and that Flight Deck's own items appear as `dev.flightdeck.account-login`
   (one per account). If a prompt does appear, `SecurityToolKeychain` is not trusted for that item.
9. **Signed out is fine.** Run `codex logout` in "A"'s tab: no badge, no notification, and it still
   launches (and signing back in as `a@…` shows nothing either).
10. **No warning for gemini and opencode.** Their Accounts group footers say Flight Deck cannot tell
    whose login it is. Nothing watches them.

Known limits, not fixed here:

- **A token that rotated is invisible until it is used.** A saved codex login whose refresh token
  has since been used up looks fine to every check this build can make; Restore reports success and the
  agent then asks to sign in. The vault only calls a login dead when the bytes lack a refresh token.
- **Running tabs keep what they have.** A claude tab that started as `a@…` and is still running when
  the folder is restored may rewrite its keychain item with its own refreshed token later (still `a@…`,
  so harmless); a tab that started as `b@…` keeps running as `b@…` until restarted. The sheet says so.
- **Stale until looked at.** With no Accounts pane open, no tab ending a turn, and no launch, a login
  swapped by hand in a terminal is noticed at the next of those. A `/login` typed inside a claude tab
  usually ends that tab's turn, which is the case that is covered.
- **Claude's keychain item is saved and restored whole,** including any MCP OAuth tokens it holds, so a
  restore also puts those back to their saved state.
- **Rewriting `.claude.json`.** Restoring `oauthAccount` re-serializes the file (two-space indent,
  keys sorted) because the file holds the rest of claude's state. No key but
  `oauthAccount` changes.
- **A keep-as-new claude home** holds only the login and `oauthAccount`: claude will run its first-run
  onboarding there once.
- **Opencode, gemini:** unsupported on purpose (above).

## `/switch-account` in codex and grok tabs (2026-11-12)

Built on a worktree branch and unit-tested; **not run in a real Flight Deck tab**, because that needs
the app running with this build and the user's own app was not to be restarted. The hook script and
CLI verb were probed against real grok 1.0.77 and codex-cli 0.167.2 in tmux with throwaway homes
(see ARCHITECTURE.md, "Agent orientation" and "A third request, `account.pick`"). A manual
checklist for a Release build on a Mac with two accounts per agent:

1. **grok, bare.** In a grok tab, type `/` and see `/switch-account` in the menu, then submit it bare.
   The tab shows `Prompt blocked by global/flightdeck: Choose an account in Flight Deck.`, the
   picker sheet opens over the window with the tab selected, and the model gets no turn (no token
   spend). Esc closes the sheet and the terminal has the keyboard back.
2. **grok, card.** Look for a card under the blocked prompt (`┃ /switch-account` over `1 Edit`,
   `2 Resend`, `3 Discard`). It did **not** appear in the tmux probes of 1.0.77 (the transcript line
   and a paused-queue toast only), though the task brief saw it. If it appears, it must be gone within
   about three seconds without anything typed into the composer. If it appears and is not cleared,
   read `GrokScreen.hookBlockedCardDiscardKey` against the real screen. If a draft was in the
   composer, it must still be there.
3. **grok, with an argument.** `/switch-account <email>` moves the tab with no picker, the tab
   restarts on that account, and the conversation continues. `/switch-account nonsense` blocks with
   the "no account matches" sentence and moves nothing.
4. **grok, a pick.** Choose a row in the sheet: the sheet shows the answer, closes, the tab moves.
5. **codex, trust.** Open a codex tab on a codex home that has never run this build. The TUI must
   not show "Hooks need review". `$CODEX_HOME/config.toml` gains exactly one
   `[hooks.state."/<session-flags>/config.toml:user_prompt_submit:0:0"]` table with a `trusted_hash`,
   and nothing in `hooks.json`. Open a second tab: the file does not change.
6. **codex, the `$` menu.** Type `$` and see `[Skill] switch-account` (probed: the menu lists the
   skill by its frontmatter name, so `$flightdeck-switch-account` finds nothing there, though the
   hook accepts it). Submit it bare: `• Blocked by hook` with
   `Choose an account in Flight Deck.`, the picker opens on the right tab. Do it with two codex
   tabs open on the same account, and from the second one: the picker must be for the tab you typed in
   (the shared daemon's environment names the first tab's token; the hook sends the thread id).
7. **codex, `/switch-account`.** Typing it is refused by codex itself ("Unrecognized command"), as
   before; nothing is submitted. Not fixable from here.
8. **Outside Flight Deck.** Run `grok` and `codex` in an ordinary terminal with the app closed and
   with it open: `/switch-account`, `$switch-account` and ordinary prompts behave as if no
   hook were installed (the model, reading the skill, runs `flightdeck account pick`, which fails plainly).
9. **Restore.** Quit and reopen Flight Deck with a codex tab open. The daemon outlives the app and
   keeps the thread it loaded, whose config predates this build or carries the old hook path: its
   hook may be missing until the thread reloads (close and reopen the tab). `$switch-account`
   still works through the model, which runs `flightdeck account pick`.
10. **Debug and Release together.** Neither a Debug build nor the tests write the hook files, the
    skill or the trust. If you run a Debug build next to the release app on one codex home, only the
    release app's tabs have the hook.

Known limits, not fixed here:

- **No removal.** Nothing deletes `$GROK_HOME/hooks/flightdeck.json`, `commands/switch-account.md` or
  the codex trust entry when the app is uninstalled. The hook script ignores a prompt outside a
  Flight Deck tab, so a leftover is inert; a user who wants it gone deletes the two grok files and
  the `hooks.state` table. Guided mode leaves more, on each account that has run a guided tab: the skill
  folders `flightdeck-new-project`, `flightdeck-guide-start` and `flightdeck-guide-explain` with their digest sidecars (in the codex and
  grok homes' `skills/` and in `~/.gemini/config/skills/`), grok's `hooks/flightdeck-guide.json` with its digest
  `hooks/.flightdeck-guide.managed`, and codex's two trust entries for `ask-gate` and `stop-gate`. Those hooks
  do nothing without `FD_GUIDED=1`, or once the app is gone, but the skills stay listed in every project on
  the account.
- **A codex without the shared daemon** (older than 0.163.0) gets no hook, only the skill: its TUI
  runs its own app-server, where the hook would need a `-c` flag and a trust of its own.
- **A CLI too old for the verb** exits 2 on the usage error, which both agents read as a block. The
  script and the CLI ship in one bundle and the hook names the running build's CLI, so this needs a
  plugin copy newer than the CLI it is pointed at.
- **Gemini/agy is left out on purpose** (one keyring account, no conversation transfer), and the
  skill is not copied into its home.

## Phone HTML file preview (2026-11-11)

Landed in `071c692b0` (`HTMLFileView.swift`: `HTMLFileScope`, `HTMLFileSchemeHandler`,
`HTMLFileNavigation`). The Release build succeeded but is **not installed on the handset**:
`deploy-phone.sh --release` stopped because Mobile3 was `unavailable` (Mobile3.local did not
resolve).

- **Install it.** Wake the phone on this Wi-Fi or plug in a cable, then run
  `./scripts/deploy-phone.sh --release --no-build`. If other commits have landed since, drop
  `--no-build`.
- **MOBILE.md item 104's HTML part has not been run on the device.** The unit tests load a real
  page in a simulator web view. Only a person can confirm swipe-back, the Safari hand-off and the
  title change on the phone.
- **Each file is read whole before WebKit gets a response.** There is no Range support and no
  progress, and a single file over `HTMLFileSchemeHandler.maxFileBytes` (48 MB) answers 500. A
  large video therefore will not play or seek. The fix is a Range-aware response that streams
  `file.read` chunks as they arrive.
- **The scope compares paths as text.** The Mac resolves symlinks in the entry's path, but the
  project path in the snapshot is not resolved. A project under a symlinked folder
  (`/tmp` → `/private/tmp`) therefore falls back to the page's own folder, and `../` links out of
  that folder 404. A fix: have the Mac send the resolved project root.
- **Page script can read the whole project while the network is on.** This was a deliberate
  choice, because CDN scripts and fonts must load. A hostile `.html` inside a project could send
  project files to the web. If that matters, add an "offline" mode that uses the visual viewer's
  content rule list (block everything except `fdfile:`).
- **Storage does not persist.** The web view uses `.nonPersistent()`, so `localStorage` resets
  each time the viewer opens.

## Phone link taps: bare URLs, code-span URLs, file paths (2026-11-09)

Landed in `c0d4d3394` and `b5fd8fe7b` (`FilePathLinks`, `URLLinkDetection.linkingCodeSpans`).
Installed on the handset with `deploy-phone.sh --release`. Not on TestFlight.

- **TestFlight upload is blocked on an Xcode sign-in.** `scripts/release-ios.sh` archives, then
  the export fails with `Failed to Use Accounts`. The distribution log says: "Failed to find an
  account with App Store Connect access for team ZM74LQ6QWG". Two archives failed this way:
  `dist/ios-0.3.3-202611091936` and `…202611092006`. They predate `b5fd8fe7b`, so do not upload
  them. Fix: sign in under Xcode → Settings → Accounts with an Apple ID that has App Manager or
  Admin access, then run the script again. It sets a new build number.
- **MOBILE.md item 106 has not been run on the device.** Unit tests show the links exist. Only a
  person can confirm that a tap opens Safari or the viewer, and that a row does not move when its
  paths resolve.
- **Paths in tool output are not linked.** Path linking runs only on prose (paragraphs, lists,
  the detail screen). Output from `ls`, `git status` or a build log would send hundreds of probes.
  If this is wanted, add a per-row probe cap, or link paths only after a tap on the row.
- **A bare `lib.rs` (no slash) still links to the web.** `NSDataDetector` reads `.rs`, `.md`
  and some other ccTLDs as domains. A path that resolves on the Mac wins, because it becomes a
  markdown link first. A path that does not resolve, or one with no `/` in front of it, still
  goes to the web. A fix: drop scheme-less matches whose extension `LocalFileLink.kind`
  recognises.
- **A missing file is retried only when its row is drawn again**, and only after 60 s. A file
  that the agent creates after its message has been on screen stays plain until the row redraws.
- **The probe count is not measured live.** The scan cost was measured: about 1.4 ms per
  2,000-character message on the simulator. The number of probes a real long conversation sends
  was not measured against a paired Mac. `FilePathIndex.probeCount` is the counter to log.

## Visual providers (P3 core), deferred

Found during the P3-core build (2026-11-01). Nothing here blocks the core.

- **Done in wave 2 (stream A):** `ProviderHost` reads `visualProviders.disabled.v2`, the bundled `fd.diagram.mermaid` and `fd.diagram.svg` ship, ThreadRunner and rounds call providers, and `provider check --sample` makes one visual per kind.
- **`fd.comp.canvas` ships (P2b)** in `Resources/VisualProviders/fd.comp.canvas/`, bundled through the `Resources/VisualProviders` folder reference.
- **Only claude makes visuals.** Streams C (the sandbox) and F (containers) have landed, and the ruling is unchanged (`HeadlessCommand.threadConfinesWrites`): grok, codex and OpenCode wait on a live `write.scoped` run that shows a job's writes kept to its draft inside a container; gemini (agy) is refused as a planning agent.
- **Agents make no canvas comps (W2A-17)** until the canvas's atomic stream. The P2b and player checklist sections are blocked on it (the player's merge is no longer part of that block).
- **W-5, the player comp's manifest entry (final review): done.** A comp's manifest `entry` is `export/index.html` from a player export. The fix (`c99bfad89`, the same change as `cc81d86d`) landed in the player merge (`integrate/canvas-player-3`); `CanvasCompTests` checks the recorded entry and `CanvasPlayerExportTests` / `player-export.test.ts` check the export's own.
- **Concurrent opencode turns on one store still race** (final review W-2). Its sessions live in one `opencode.db`, so the merge's per-file rule is per database: a later-ending turn that changed the database replaces an earlier one's. Claude, codex and grok merge per session file.
- **The session prune reads only the default intakes folder** beside the store. A debug instance with its own state folder shares the store, so its sessions count as unreferenced and go after 30 days unused.
- **Publish the agent VM's supply (stream H).** Run `.github/workflows/agent-image.yml` (on master,
  or by hand), make the `agent` and `agent-kernel` GHCR packages public, then
  `scripts/agent-vm-pins.sh <run id>` and commit. Until then the pins are placeholders and macOS 26
  Macs keep using Docker.
- **A per-HEAD repo snapshot for micro-VM turns** (stream G's mitigation). The repo is a virtio-fs
  share, and a first tree walk pays a round trip per stat: `rg` over this repo takes about 1.2 s on
  8 vCPUs, against 0.3–0.5 s in Docker. A cached read-only ext4 of the tracked files per HEAD
  measured 0.75 s first and 0.07 s warm, but a per-turn build costs more than it saves (906 MB
  tracked).
- **Notarize a build with `flightdeck-agent-vm`.** Developer ID signing with the hardened runtime and
  the virtualization entitlement was measured to run VMs (G). A notarized build has not been made.
- **Seccomp in the micro-VM.** Containerization applies it only through an OCI runtime in the guest.
  The VM is the boundary today.
- **Session files' times come from the container's copy at exit** (`cp -R` without `-p`), so "newer write wins" orders turns by when they ended. Preserving the CLI's own times needs a Dockerfile change (an image rebuild).
- **`visuals.md` still lists a provider's `Instructions:` path,** which a confined agent can't read; a visual job inlines the instructions, so it is only noise for a thread turn.
- **Image reading is claude only.** Codex, grok, gemini and OpenCode reviewers get visual sources; a full-tier `image.read` cell that has each read a known PNG would settle which can see it.
- **The Mac draws `svg`, `png` and Mermaid revisions only.** An `html` provider's page is not drawn on the Mac yet (the phone runs it); the Mac's content rules are already in place for it.
- **Triage's cost is time and tokens, not money.** There is no model price table; `VisualOffer.scale` scales a manifest's estimate by model family.
- **A round-made visual keeps `pending` in its fence.** Every reader counts a block with a stored primary as made, so nothing depends on the word; removing it needs a tape command a round job (no thread) can send.
- **Snapshots are drawn for shaping and review intakes,** not for one mid-release.
- **xcrun seed `prepare()` refusals have no tests** (symlink, wrong owner, wrong mode), and neither has a failed warm. Inject a temp `xcrunSeedFolder` to test them.
- **Cross-process warm race.** Two processes warming the seed at once can leave a partial or cold cache. It is slower, not unsafe.
- **A failed warm is not retried in-process.** The runs after it use a cold cache until the app restarts.
- **The xcrun tests warm the real** `~/Library/Caches/dev.flightdeck/xcrun-seed` on whichever Mac runs them.
- **A broken repo provider falls through** to user and bundled silently in the registry. The Settings row shows the broken row beside the winner, but no other caller does.
- **`.repoDataOnly` skips the digest.** Revisit if a contract adds executable fields.
- **xattrs are not hashed**, and `.DS_Store` or swap files ask for re-approval. Both are accepted.
- **Manifest minors:** the contract is read only after the full TOML parse (so contract-2 syntax gives a parse error, not "needs a newer Flight Deck"); the root missing-key line number is cosmetic; a self-loop hop limit (`a`→`a`) is untested; the fallback `[` break also matches a multi-line array line.
- **`provider check` minors:** line numbers for missing files come from a text search of `provider.toml`.
- **Skill installer:** the sidecar write and `removeStaging` were fixed for links and live staging folders, but a refresh of a folder that has a `.git` never happens by design.

## Canvas comps (P2b), deferred

- **A failed comp edit is not shown on the block.** ThreadRunner records why in `threads/comp-edits/<visual>-r<n>.failed`; the block keeps the old revision and says nothing.
- **Pins are mirrored only when the Mac asks** (a comment added in Comment mode, or entering it). A comment made in the canvas window itself reaches `pins.json` the next time the block enters Comment mode.
- **A player export near its 64-file cap would not open on the phone.** The phone refuses a revision of more than 64 files (`VisualLoader.maxFiles`), and a comp revision adds its snapshots and `canvas.ref.json` to the export. Raise the phone's cap for comp revisions, or have the export count them (spec, "Errata: wave 2 player").
- **Closed declarative shadow roots in a comp's own HTML are not watched** by the viewer's frame refusal; every script route to a closed root is closed. A script-running srcdoc frame in such a root runs, but loads no URL and reaches nothing (spec, "Errata: wave 2 player", Residual).
- **Re-rendering an old checkpoint** after the kit moves on (`version_missing`) stays a follow-up (§18).

## Resolved (kept for the reasoning trail)

- **Phone log fetches blocked the phone's main thread and always timed out — FIXED
  (2026-10-15).** Open since 2026-09-26. `connector.onPhoneRequest` read
  `OSLogStore(scope: .currentProcessIdentifier)` inside `MainActor.assumeIsolated`: 18.7 s on an
  iPhone 15 Pro, so every fetch missed `askDeadline`'s 10 s and froze the UI for the whole read.
  A diagnosis pass on 2026-10-14 froze the phone itself, once per fetch. Timed by stage over a
  60 s window: open 119 ms, `position(date:)` 0 ms (it seeks nothing), 14.1 s to walk 1,019
  entries unfiltered, and 27.3 s for the app's 6 lines through the subsystem/category predicate,
  evaluated per entry in-process. So `askDeadline` was never the problem. Every `PhoneLog` line
  now also goes to `PhoneJournal` (`Caches/phone.log`). Fetches read that file on a utility
  queue: 6 ms, 0.22 s end to end. The same work added `MainStallWatch` (stack samples of every
  main-thread stall over 250 ms, written as taken) and `scripts/phone-stalls.sh`, which reads
  both over `devicectl` and symbolicates them (`PhoneJournalTests`, `PhoneLogTests`,
  `MainStallWatchTests`).

- **Every paired host stuck "offline" behind one Keychain prompt — FIXED (2026-10-10).** The
  11:57 Release was signed by `Apple Development: the maintainer (NEXCPPHDU2)`, team 2T9E3N27J8.
  The `dev.flightdeck.host` items trust `Apple Development: dana@personal.example (KH7XHRF6M9)` with
  partition `teamid:ZM74LQ6QWG`, so securityd prompted at launch (12:05:31). `HostService.start()`
  read every key in one detached task and opened no link until the last read returned, so the
  unanswered prompt kept m3 and jeeves undialled for over two hours. `host ls` showed only
  "offline", and testq fell back to local-only without a word. The sample showed the cooperative
  thread parked in `SecItemCopyMatching`. The unified log had no outbound :47410 connection
  since launch. Now each host's read runs independently, a slow read says it is waiting on the
  Keychain, and a failed read is retried on a capped backoff (`HostKeyReadTests`).
  **Remaining:** see "Host keys in the legacy keychain" below.

- **SIGSEGV in `posix.getenv` on libghostty's `sentry-init` thread — FIXED (2026-10-09).** A
  Debug app relaunched by the UI tests crashed with the main thread in libghostty's
  `ensureLocale`. `ghostty_init` spawns `sentry-init`, which walks `environ` without libc's lock,
  then `setenv`s LANG and LANGUAGE when LANG is unset (every Dock/Finder/XCUITest launch); adding
  a variable frees the old `environ` array under the walk. A C repro of that pattern segfaults on
  this Mac in 2 of 3 runs. `LaunchLocale` now sets what `ensureLocale` would, before
  `ghostty_init`, so libghostty mutates nothing (`LaunchLocaleTests`). **Remaining:** an
  unloadable `LC_ALL`/`LC_*` in the app's launch environment still makes `ensureLocale` fall
  back and `setenv` — only reachable by `launchctl setenv`-ing a bad value; not handled.
- **Teardown UAF hazard on window close — FIXED** in the multi-session foundation. The
  hazard was that `GhosttyApp.deinit` frees the libghostty app synchronously while
  `Ghostty.Surface.deinit` defers `ghostty_surface_free` to a later main-actor `Task`, so a
  per-view `GhosttyApp` could be freed before its surfaces. `GhosttyApp` is now a
  process-wide singleton owned by `AppDelegate` (`Sources/FlightDeck/AppDelegate.swift`) and
  is not constructed per view, so it outlives every surface free. Guarded by
  `Tests/FlightDeckTests/SurfaceLifecycleTests.swift`.
- **XCUITest saw no window — FIXED.** The initial `WindowGroup` window was gated behind the
  macOS window-restoration handshake, which only a LaunchServices launch completes; XCUITest
  raw-execs the binary. All UITests now pass `-ApplePersistenceIgnoreState YES`. Full
  postmortem: [done/HANDOFF-smoke-gate.md](done/HANDOFF-smoke-gate.md).
- **⌘Q (and any menu shortcut) swallowed by the terminal — FIXED.** AppKit runs a view's
  `performKeyEquivalent` ahead of the main menu, and the vendored Ghostty surface claimed
  every libghostty binding. `Sources/FlightDeck/MenuKeyEquivalents.swift` now offers consumed
  bindings to `NSApp.mainMenu` first; it is keyed to no specific shortcut, so menu items
  added later are covered automatically.


## Plan archive and Move to Trash (2026-10-12) — open items
- The collapsed Intakes rail (`IntakeRail`) draws archived plans undimmed under Show Archived;
  only the expanded list badges them.
- Move to Trash has no Undo: the Trash is the recovery path (Finder's Put Back).
- The UI test checks the row leaves the list after Move to Trash, not that the directory is in the
  Trash: the test runner cannot read `~/.Trash` without Full Disk Access. The unit suite covers
  the trash call (`IntakeServiceArchiveTests`).
- Archived plans are hidden from the phone by `intakes(forProject:)`; the phone has no
  archive control and no way to see archived plans.

## Default account or pool per agent (2026-10-12) — unverified

Built and unit-tested (`AgentAccountDefaultTests`) with no GUI run: the SwiftUI shell
(`AccountsSettingsTab` menus and capsule, the Projects picker's "Default (…)" title) is unseen.
- **GUI check.** Settings → Accounts with two claude accounts and a pool: right-click an account
  inside the pool, choose Make Default; the "Default" capsule moves to that member, the footer
  reads "…use “X”." (no ", the topmost"), and Settings → Projects shows "Default (X)" for a
  project with no account. Right-click the pool header, Make Default; the capsule moves to the
  header, the footer says "…use the “P” pool.", and a new tab in an unassigned project takes a
  lease (Flight Control → Capacity shows it under P). Use Topmost as Default restores the old
  capsule and footer. Remove the default account (or the pool): the capsule returns to the top.
  A gemini group and the unpooled-accounts header must offer no Make Default.
- Not covered: a real tab restored after relaunch under a pool default re-leasing through
  `reconcileTabLeases` (the resolver half, `reacquire`/`thawPlan`, is tested).
- The Capability Index's unset Default now follows the agent default when one is set (an
  explicit choice beats `defaultIndexPool`'s guess); its own stored choice still wins.
- An older build that SAVES `preferences.v1` drops the new key, so the default silently reverts
  to the topmost account there; it never fails the decode.
- Removing a pool that is the default says nothing about the default in the confirmation text
  (projects assigned to it are counted; the agent default is not).

## Account assignments cascade from folders (2026-10-13) — unverified

Built and unit-tested (`FolderAccountCascadeTests`: resolution order, per-agent independence,
component-wise ancestry, standardization, worktrees, removal clearing folder records, resolver
lease / `thawPlan` / `reacquire`, `/switch-account` `isAssigned`, picker titles, round trip) with
no GUI run: the Add Folder… panel, the folder icon rows and the "Inherit from …" menu title are
unseen, as is the prune of an empty added folder.
- **GUI check.** Settings → Projects → Add Folder…, choose a folder that holds two open projects
  and is not itself one. It appears with a folder icon and is selected. Under Accounts pick a pool
  for claude. Select a project beneath it: its claude picker reads "Inherit from <folder> (<pool>)"
  and a new claude tab there takes a lease (Flight Control → Capacity). Pick an account in that
  project: the tab uses it, and choosing "Inherit from …" again clears the override. Select
  another row before assigning anything to a freshly added folder: it disappears. The sidebar
  "Configure…" badge and the New Session menu's checkmark on the child should show the folder's
  account.
- The cascade is by path, so a worktree stored OUTSIDE its project's directory does not inherit
  the project's assignment (only an ancestor folder's, if the paths line up).
- The Accounts pane's "N projects use this pool" count includes folder records but not the
  projects that only inherit.
- An older build ignores nothing new here: folders are ordinary `projectSettings` entries, so it
  shows them as projects and applies them only to the exact path.

## Host keys in the legacy keychain (open, 2026-10-10)

A build signed by any identity other than the one that created a host's key prompts for that key
at launch. Two ways to stop it:

1. **Sign every release with the ZM74LQ6QWG identity (`dana@personal.example`), and have the release
   refuse any other team.** This removes the prompt at its source. The item ACL is already a
   designated requirement (leaf CN plus team), not a cdhash, so rebuilds signed by the same
   identity are trusted without a prompt. This check belongs to the release scripts.
2. **Move the items to the data-protection keychain** (`kSecUseDataProtectionKeychain`, with a
   `keychain-access-groups` entry `ZM74LQ6QWG.dev.flightdeck.host`). Access is then by team, not
   by ACL, and there is never a prompt. It is not small:
   - `keychain-access-groups` is a restricted entitlement. The installed app has no
     `embedded.provisionprofile`, and without one AMFI refuses to launch it. A Developer ID build
     needs a Developer ID provisioning profile with Keychain Sharing, and the headless release
     build needs `-allowProvisioningUpdates` or a checked-in profile.
   - It needs a one-time migration: read the legacy item (which may prompt once more), write it
     to the data-protection keychain, delete the legacy item, and fall back to the legacy read
     while any item remains there. `KeychainPairedMacStore` and the phone are unaffected.
   - The SecAccess / trusted-application route is deprecated. Do not use it.

Recommendation: (1) now, because it is cheap and fixes the cause. Then (2) when the app gains a
provisioning profile for another reason.

## Deferred to the harness-adapter / block-model phase

- **`action_cb` is partial by design, not by omission.** Wired: `quit`, the clipboard callbacks
  (`read`/`write`/`confirm_read` — libghostty does no pasteboard I/O itself, so these are what
  make ⌘C/⌘V work at all), `close_surface_cb`, `open_url`, `mouse_over_link`, `mouse_shape`,
  `mouse_visibility`, `pwd`, and the four search actions.

  Everything else libghostty can emit is deliberately unhandled and is **not** a TODO. Flight
  Deck is a session manager with one surface per session, so Ghostty's own tab/split/window
  actions (`new_tab`, `new_split`, `goto_tab`, `goto_split`, `toggle_fullscreen`, …) would
  duplicate or fight the sidebar, and title/notification actions are already served by
  `TranscriptWatcher` and `SessionNotifier`. Returning `false` is the honest answer for those.
  Add one only when a concrete need appears — not to fill in the table.

## Build reproducibility (known limitation)

- **CI / arbitrary clean host is blocked on upstream Zig #31658.** Ghostty pins Zig 0.15.2,
  whose Mach-O linker mis-parses the macOS 26.4+ SDK `libSystem.tbd`; the fix is only in Zig
  0.16.0, which Ghostty rejects. Our build works because it shims Zig at a locally-present
  `MacOSX15.4.sdk` (see `scripts/build-libghostty.sh`, which fails fast with a clear error if
  that SDK is absent). Unblocks when Zig ships a 0.15.x backport or Ghostty accepts 0.16.

## Deliberate choices worth remembering (not defects)

- **Paired-device secrets (`Preferences.pairedDevices`) live in `UserDefaults`, not the
  Keychain.** That is a plist in the user's home directory, readable by anything running as
  them — the same exposure `sessions.json` and the agents' own credentials already have, and
  it is consistent with the mobile companion spec §3's trust model ("a QR on an unlocked Mac
  is seen only by someone who could already use the Mac"), not an oversight. What it does and
  does not expose: reading the plist gets you every paired device's 32-byte PSK, which is
  enough to connect to this Mac's fleet listener as that device until it is revoked; it does
  not get you anything already on disk elsewhere (session content, agent credentials) that a
  local attacker with plist-reading access could not already reach some other way. The
  phone's own copy is Keychain-backed (`KeychainPairedMacStore`) precisely because the phone
  is the side that leaves the building. It is not Keychain-grade on the Mac side, and someone
  will eventually ask why. Revisit if paired devices ever need to survive a `defaults delete`,
  or if the trust model changes to assume a less-trusted local user.
- **`SWIFT_VERSION: "5.0"`** in `project.yml` (Swift 5 language mode under the Swift 6.3
  compiler) — chosen to compile the vendored Ghostty code without Swift-6 strict-concurrency
  breakage. Diverges from the plan's `6.0`/spec's "Swift 6"; revisit only if Flight Deck's own
  code is later isolated into a Swift-6 module separate from the adapted Ghostty sources.
- **Non-sandboxed entitlements** (no `app-sandbox`, `disable-library-validation` on) — required
  for a terminal linking a non-notarized static `libghostty`.
- **The packed QR keeps the Mac's display name and Bonjour service name, where the
  short-pairing-code spec's §8 said it could drop both.** §8's reasoning does not hold against
  the shipped code: `FleetSnapshot` (`Sources/FleetKit/Wire.swift`) carries no Mac identity at
  all, so the display name does *not* "arrive with the first snapshot"; and
  `FleetService.serviceName` is `<sanitised host>-<install suffix>`, stable per Mac and not
  derivable from a slot — `FleetConnector.startBrowsing` matches Bonjour results against
  exactly that string, so a phone without it cannot rediscover its Mac after either moved.
  Carrying both, length-prefixed, costs 43 bytes of a 98-byte payload. The measured QR
  improvement is in `PairingCodeImageTests.testThePackedPayloadProducesAMateriallySmallerQR`;
  read the numbers in its failure message rather than trusting §8's predicted QR version,
  which assumed a ~55-byte payload. **The cheaper route, if the density ever matters more:**
  add `macName` and `serviceName` to `FleetSnapshot` (decoded with `decodeIfPresent`, so
  already-paired phones are unaffected), then drop both from the payload and make §8's claim
  true. That is a wire change and wants its own slice.
- **A typed pairing stores no remembered endpoints.**
  `FleetModel.adopt(key:serviceName:macName:)` writes `PairedMac(endpoints: [])` on purpose: the
  seal carries the key and the Mac's name and nothing else, and off-LAN typed pairing is
  explicitly out of scope (spec §11). The phone finds its Mac by browsing `_flightdeck._tcp` for
  the service name it paired under, which is what `FleetConnector` does anyway. A phone paired
  by *QR* still gets one endpoint, from the code. If typed pairing ever needs to survive leaving
  the LAN, the fix is the phone recording the address it actually connected on — not widening
  the seal.
- **Flight Control Observe polls on `WatchClock`-registered, mtime-gated `stat`s, not FSEvents,**
  though the design spec called for FSEvents. `FlywheelWatcher`
  (`Sources/FlightDeck/Flywheel/Observe/FlywheelWatcher.swift`) mirrors
  `SessionStatusWatcher`'s own documented stance against vnode/FSEvents watches
  (`SessionStatusWatcher.swift:13-16`): both `.beads/beads.db` (SQLite-WAL) and git's own
  write pattern touch a file through create-temp-then-rename or multi-file-then-fsync
  sequences that vnode watches observe unreliably. A `stat` per watched path every
  `WatchClock` beat is orders of magnitude cheaper than a subprocess spawn, so `drain()` pays
  that cost every tick and only shells out to `am`/`br` (`repollNow()`) once a watched path's
  mtime has actually moved — the spec's real intent ("don't poll `am`/`br` on a dumb timer")
  is preserved, just on a cheaper, already-established, already-tested watcher shape instead
  of FSEvents.
- **`FlywheelNotifier.blockThreshold` (default 120s) and `FlywheelObserveService.stallThreshold`
  (default 600s) are compile-time constants, not user preferences.** Both are constructor
  parameters with defaults (`FlywheelNotifier.swift:43`, `FlywheelObserveService.swift:25`),
  and the real app wiring (`FlightDeckApp.swift`, `SessionStore.swift`) uses those defaults
  with no override surface anywhere in `Preferences`. Nothing about the notifier/service
  design blocks surfacing either as a per-project or global preference later — there's just
  no UI for it yet.
- **A refreshed reservation lease is treated as stall continuity, not release+reacquire.**
  `FlywheelObserveService.enable`'s poll closure passes the previous projection into
  `FlywheelProjection.project(..., previous:)` on every poll, and the projection carries a
  held file's stall clock forward across a lease refresh rather than resetting it —
  deliberate, so an agent that keeps renewing a lease on a file it's silently stuck on still
  reads as stalled after the renewal, instead of the renewal resetting the "how long has this
  really been held" clock to zero. `FlywheelNotifier` tracks its own separate `firstSeen`
  clock per cause key on top of that (see its doc comment) — the two clocks answer different
  questions ("has this condition been continuously true" vs. "when did we first see it") and
  must not be conflated.

## Minor cleanups (safe to defer; optional wrap-up commit)

- `scripts/build-libghostty.sh`: add `-f`/`-fS` to the `curl` download (bad HTTP responses are
  already caught by the subsequent `shasum -c`, just less directly).
- **The flag catalog is a snapshot of `claude --help` at 2026-08-11.** New `claude` releases
  add options that will fall through to passthrough with a warning until the catalog is
  updated. That degradation is by design, but the catalog is worth re-auditing whenever
  Claude Code ships a notable release.

## Deferred from session name sync (2026-08-11)

Reviewed, real, and deliberately not fixed on that branch. Rulings recorded so the next
reader doesn't re-derive them.

- **`TranscriptWatcher` polls at 2 Hz forever when `claude` never runs**, with no backoff or
  cap. Negligible today — it is a `stat` of a nonexistent path — but worth a cap if session
  counts grow.
- **Actor-isolation inconsistency across the seams.** `TextInjecting` and `SessionPersisting`
  are `@MainActor`; `SurfaceProvider` is not. `TranscriptWatcher` also calls `@MainActor
  drain()` synchronously from a non-isolated `@Sendable` timer handler — dynamically correct
  (the queue *is* `.main`) but it only compiles because of `SWIFT_VERSION: "5.0"` above. This
  is Swift-6-migration work, not a defect in the feature.
- **`testRestoreSelectsFirstSurvivingSessionWhenSelectionIsDropped` is a weak regression
  guard.** It pins that restore's selection fallback uses an ordered collection rather than a
  `Set`, but with two survivors a regression to `Set` would still pass roughly half the time
  (Swift's hash seed is per-process). Adding survivors only moves the odds; if it is ever
  revisited, assert the full restored ordering instead.
- **`SessionStore.selectSession(_:)` has no production caller.** The sidebar's
  `List(selection:)` binds `selectedSessionID` directly, and persistence now hangs off that
  property's `didSet`. The method is still exercised by `SessionStoreTests`; left in place
  rather than deleted, but it is dead weight if nothing adopts it.
- **No automated test covers a background launch, which is where the input monitors broke.**
  `SidebarInputMonitor` and `ToolOverlayInputMonitor` used to latch
  `NSApp.keyWindow ?? NSApp.mainWindow` at startup; both are nil for as long as the app is
  inactive, so an app relaunched behind a terminal — every `scripts/swap-release.sh` release —
  ran with double-click-to-rename, Return-to-rename and the tool-cluster fade-in dead, while
  context-menu rename kept working and hid it. Fixed by asking `SessionWindow` per event, and
  `SessionWindowTests` measures the nil-while-inactive fact that caused it. What is *not*
  covered is the end-to-end path: `XCUIApplication.launch()` always activates the app, so the
  smoke suite cannot enter the broken state and never could have caught this. Any future
  monitor that captures a window at startup will reintroduce it silently — verify such changes
  by relaunching the real app in the background, not by a green suite.
- **A small delay before Return, if typing ever fails to submit — RESOLVED for codex, and
  it was real, not merely hypothetical.** This entry originally flagged the risk for claude's
  `SessionStore.rename`, which sends the command text (a paste, via `sendText`) then Return (a
  key event, via `sendReturn`) back to back, and speculated that "a program that debounces
  paste input could in principle still be assembling the paste when the keypress lands."
  claude showed it too, later — see the next entry. codex showed it first:
  live-isolated against codex-cli 0.153.4 (`scripts/adapterprobe/ptyscreen.py`'s `submit()`),
  a Return arriving in the same burst as the text before it is folded into that paste and
  inserted as a literal newline instead of submitting — reported by a user as "it types the
  text, but instead of submitting... it just inserts a newline." Fixed in `CodexTextChannel
  .submit`/`.submitRename` by giving `sendReturn()` its own `settle` hop, separate from the
  text's — see that file's doc comments. `AgentTextChannel.submit`'s protocol contract changed
  to allow `settle` more than once as part of the fix, with `onFinished` (not settle) now
  carrying the one-shot completion guarantee `SessionStore.inject` depends on — the same
  `onFinished(Bool)` shape `AgentRenameTyping` uses, and for the same reason. Do **not** "fix"
  a future case like this by putting the terminator back inside the text, which is the bug
  that `TextInjecting.sendReturn()` exists to avoid.
- **claude folds a same-chunk Return into the paste too — FIXED 2026-11-08, by waiting for the
  paste on screen rather than for a fixed delay.** `flightdeck send` to a tab opened about ten
  seconds earlier (session `94CCDAC4`, Robot Summer Camp account) typed the message and left a
  newline after it instead of a turn, and `send --wait` timed out three times. The prompt log
  (`~/Library/Logs/flight-deck-prompt.log`) shows the one send typed at 18:54:11.285, while the
  tab's transcript shows claude only ran the `/rename` typed before it at 18:54:11.600: claude was
  still catching up on its own startup. Replayed byte for byte against claude 2.1.319 in a pty, a
  paste and its Return in one write were left unsent in 8 of 10 runs, with or without the
  `/rename` first; with the Return written 150ms after the paste, 5 of 5 submitted. ghostty
  writes both from one main-thread tick, so whether claude reads them as one chunk depends on
  how busy claude is, which is why idle long-running tabs almost never showed it.
  `ClaudeTextChannel.submit` now holds Return until the composer shows the paste
  (`pressReturnOnceThePasteShows`), one settle hop at a time, up to `pasteWaitHops` (about 2s),
  then sends it regardless. A fixed extra hop, as codex has, was rejected: it opens a gap on the
  wire, but a claude still busy when the hop ends reads both writes as one chunk anyway. Pinned
  by `ClaudeReturnAfterPasteTests`. **Not covered:** the fixed hops in `CodexTextChannel` and
  `GrokTextChannel` have the same weakness under load and were left as they are, and
  `GeminiTextChannel.submit` still sends text and Return in one tick.
- **`CLAUDE_CODE_CHILD_SESSION` in the inherited environment turns transcript saving off**,
  which silently kills inbound rename sync — the watcher tails a file that is never written.
  Claude Code sets this marker for nested sessions; a `claude` inheriting it prints
  *"Transcript saving is off — inherited CLAUDE_CODE_CHILD_SESSION marker"* in its status
  line. Launching Flight Deck from Finder / `/Applications` gives a clean LaunchServices
  environment, so this does not bite in normal use — but launching it from a terminal that
  is itself inside a Claude Code session does. If inbound sync ever looks dead, check that
  status line first. `Ghostty.SurfaceConfiguration` exposes `environmentVariables`, so the
  defensive fix (clear the marker for spawned sessions) is available if this proves to be
  more than a development-time footgun.

  **Update (preferences, 2026-08-11):** now fixed behind a preference. `ShellSettingsTab`
  exposes *Clear `CLAUDE_CODE_CHILD_SESSION` in new sessions*, defaulted **on**, which blanks
  an inherited marker via `Ghostty.SurfaceConfiguration.environmentVariables`. The marker is
  blanked rather than unset because the surface config can only set variables; `claude`
  treats an empty value as absent.

## From session creation UX (2026-08-11)

- **A single click on a sidebar row's title text did not select the row — FIXED.** The
  `Text` in `SessionRow` carried `.onTapGesture(count: 2)` for inline rename, and that
  recognizer swallowed the single click before the enclosing `List(selection:)` saw it, so
  the one part of the row users aim at was the one part that did not work.

  Two plausible-looking fixes are **not** fixes, both confirmed by test rather than
  argument: `simultaneousGesture(TapGesture(count: 2))` still does not let the click reach
  the List, and pairing a count-2 with a count-1 recognizer leaves the count-1 handler never
  firing at all — an explicit handler assigning `selectedSessionID` did not run. Don't
  re-attempt either.

  **Superseded twice since.** `SessionRow.handleTitleTap()` — a single tap recognizer that
  detected the second click itself — was removed in `b18b86a` because ANY tap recognizer on
  the row blocks drag-to-reorder, and `testDoubleClickRenamesSession` went with it. The
  AppKit recognizer that briefly replaced it was also removed, measured. Double-click is now
  detected entirely outside the row by `Sources/FlightDeck/SidebarInputMonitor.swift`; see the
  project-tabs section below for the four mechanisms tried and the three that failed. The
  title-click-selects-the-row assertion survives, inside the consolidated smoke test.

## Sidebar row hover no longer covers the full row width

`SessionRow` reveals its close button on hover. That hover is `.onHover` on the row's
HStack with **no** `.contentShape(Rectangle())`, so it follows the row's actual content:
the empty gap between the session title and the trailing status icon does not trigger it,
and sweeping the pointer across a row can flicker rather than hold.

The contentShape was removed deliberately (see `b5d4a07`). With it, the HStack became a
hit-test participant and competed with the title's `.onTapGesture` for click ownership,
intermittently swallowing the second click of a double click and breaking rename — 4
failures in 5 runs of `testDoubleClickRenamesSession`, against 9/9 before this branch met
master's hand-rolled double-click detection in `66cb7f2`.

Two fixes were measured and rejected, so don't re-try them blind:

- **`NSTrackingArea` via `NSViewRepresentable` in `.background()`** — worse. A real
  `NSView` takes over the row's hit-test geometry: 6 of 6 runs failed with
  `Not hittable: StaticText ... session-row-title`.
- **`.contentShape` + `.onHover` on a transparent SwiftUI layer behind the row** — fixes
  the click theft (6 of 6 rename runs passed) but breaks hover itself, because the content
  in front swallows the hover the layer needs to see. Both hover tests failed.

Restoring full-width hover needs a mechanism that does not join SwiftUI's hit-testing and
does not sit in front of or behind the row's content in a way that intercepts either
clicks or hover. Worth revisiting if the flicker proves annoying in practice.

Related, still open: `.onHover` does not fire while a trackpad scroll is in flight, so a
row can hold a stale hover state after scrolling.

## From project tabs (2026-08-14) — RESOLVED 2026-08-15, kept for the finding

The two `.onMove` questions below are now answered, and the third turned out to be a real bug
that shipped. Both are covered by UI tests in `TerminalSmokeTests`.

1. `.onMove` **does** give drag-to-reorder on a macOS `List` with no edit mode. Verified.
2. It **does** coexist with the existing `.dropDestination(for: URL.self)` folder drop on the
   same `List`. Verified. The `.draggable`/`.dropDestination` fallback recorded in
   `docs/superpowers/specs/2026-08-14-project-tabs-design.md` was not needed.

**The finding worth keeping: any tap recognizer on a row blocks that row's list drag.**

Two bugs shipped from this, both reported by the maintainer against the merged build:

- Project headings could not be dragged **at all**, because `ProjectHeaderRow`'s `HStack`
  carried a row-wide `.onTapGesture { toggle() }` for collapse.
- Session rows could not be dragged **by their title text**, because that `Text` carried the
  hand-rolled double-click rename detector. The rest of the row dragged fine, which is exactly
  what made it look like a partial failure rather than one mechanism.

Measured, not inferred: with a recognizer present the drag assertion fails and the control
assertion (dragging blank row space) passes; with it removed both pass. `.onTapGesture` and
`.simultaneousGesture(TapGesture())` were both tried and both blocked the drag — simultaneity
does not help, because the list's reorder is AppKit-level rather than a SwiftUI gesture, so
there is nothing for SwiftUI to arbitrate against.

Fixes: the project toggle moved onto the chevron as a `Button`; session rename moved to the
row's context menu. `.contentShape(Rectangle())` was kept on the project header — it is what
makes hover cover the full row, and on its own it consumes nothing.

**Rule for anything added to a sidebar row: add nothing to the row.** No *SwiftUI* tap gestures
(they eat the mouse-down the drag needs) and **no `NSViewRepresentable` either** — measured on
this branch at 5 of 5 smoke failures with `Not hittable: StaticText … session-row-title`, even
with `hitTest(_:)` returning nil. `hitTest` keeps a view out of AppKit's hit-test path but not
out of the accessibility geometry XCUITest measures, which is the same cause as the older
tracking-area finding. Safe: a `Button` on a small control, a context menu, or an out-of-band
event monitor (`Sources/FlightDeck/SidebarInputMonitor.swift`).

Two further mechanisms were tried on this branch and also failed, both worth not repeating:
an `NSClickGestureRecognizer` on the table view attaches correctly but never recognizes,
because XCUITest's synthetic double-click emits two mouse-*downs* (the second already carrying
`clickCount == 2`) and **no ups at all**; and `.onKeyPress(.return)` on the `List` never fires,
because the terminal `SurfaceView` holds first responder and neither a click nor Tab moves it —
a `@FocusState` on the `List` never reported true.

Closed: **double-click renames a session again**, and **Return-to-rename is implemented.** Both
live in `SidebarInputMonitor`: a passive `.leftMouseDown` monitor renames on `clickCount == 2`,
and Return renames the selected row when the sidebar's table is first responder. The sidebar
takes first responder when you click the row you are *already* on — not on every click, because
switching session re-parents the terminal surface and `TerminalPane` asynchronously calls
`Ghostty.moveFocus(to:)`, which would take focus straight back. Rename is reachable three ways:
double-click, Return, and the row's context menu.

Four more from the whole-branch review of this same commit, none exercised in a running app:

1. **`NSAlert` Escape key on the close-project confirmation.** In
   `Sources/FlightDeck/ProjectCloseConfirmer.swift`, `addButton(withTitle: "Cancel")` gets
   Escape as its key equivalent automatically — but the very next line,
   `cancel.keyEquivalent = "\r"`, overwrites it, and an `NSButton` has exactly one key
   equivalent. Return correctly takes the safe (Cancel) path, but Escape most likely no
   longer dismisses the alert at all, which is a HIG regression on the one alert the spec
   singles out for HIG treatment. Watch for: pressing Escape on the close-project alert does
   nothing.
2. **Accessibility on `ProjectHeaderRow` — now partly MEASURED, and worse than assumed.**
   `.accessibilityElement(children: .combine)` merges every descendant into one element, so the
   close button's own `accessibilityIdentifier("close-project")` is not queryable at runtime
   and its `accessibilityLabel("Close Project")` is superseded by the row's combined label.
   New evidence (2026-08-15): a UI test querying the header by identifier reads its `label` as
   the **empty string**, so the carefully composed
   `"flight-deck, 3 sessions, collapsed, waiting for you"` label is not reaching the
   accessibility client at all — the `testProjectHeadingsReorderByDragging` test had to assert
   on session-row order instead, because comparing header labels compared `""` to `""` and
   passed vacuously. If XCUITest cannot see it, VoiceOver most likely cannot either, which
   would make the whole collapsed-summary label dead weight. Worth checking with VoiceOver
   directly before redesigning. The collapse toggle is now a `Button` on the chevron, which
   VoiceOver can reach; the close button is still inside the combined element. Candidate
   remedy: drop `children: .combine` in favour of an explicit label on the row plus
   `.accessibilityHidden(true)` on the decorative parts, so the real controls stay reachable.
3. **`ProjectsSettingsTab` nests a `NavigationSplitView` inside a `VStack`.** Legal SwiftUI, and
   the split view's own body is unchanged by this branch, but a `NavigationSplitView` expects
   to own its container's sizing, and that can misbehave when it is not the top-level view.
   Nobody has opened Preferences → Projects since this change landed. Watch for: the project
   list/detail split rendering at the wrong size, or the bottom "Confirm before closing…" row
   squeezing or overlapping the split view.
4. **`closeProject` writes the snapshot N+1 times.** It routes through `closeSession` once per
   child (deliberately — see that method's doc comment — to avoid a second copy of the
   teardown list), and `closeSession`'s `selectedSessionID` `didSet` persists on every call, plus
   `closeProject` persists once more itself. Closing a ten-session project is eleven
   synchronous main-thread atomic file writes for one user gesture. Correct but wasteful, and
   it lands right after `perf: cut main-thread file work and idle timer wakeups`, which was
   trying to reduce exactly this. Candidate remedy: a private
   `closeSession(_:persisting:)` that the loop calls with `persisting: false`, or a
   suppression flag held for the duration of the loop.

**Stale confirmation alert on a double-clicked ✕.** `SessionSidebar.close(projectAt:)` spawns
a `Task` per call with no de-duplication, so double-clicking a project's close button starts
two `ProjectCloseCoordinator.requestClose` calls and can show two confirmation sheets for the
same project. Confirming the second one is a harmless no-op — `closeProject` re-resolves the
project by `Repo.ID` and does nothing if it is already gone — but the phantom second alert is
visible to the user. Candidate remedy: a `@State private var closing: Set<Repo.ID>` guard in
`SessionSidebar`, checked and inserted before starting the `Task` and removed when it
completes.

## From auto-resume & persisted unread (2026-08-15)

- **Status transitions want a state machine.** `applyRegistry` now computes each tick's
  edges once as `[StatusTransition]` and hands them to three consumers — `applyReadState`,
  `deliverNotifications`, and `cancelSupersededPrompts`. That is a seam, not a solution:
  each consumer still decides for itself what a given edge means, and the decisions are
  entangled (a `nil -> idle` edge is "launching" to the read policy and "ready" to the
  prompt queue). The motivating evidence is the bug fixed on that branch: `applyReadState`
  pruned marks with `unreadIdle.formIntersection(current.keys)`, which is correct for a
  session whose `claude` exited and wrong for one whose `claude` has not started yet — the
  two are indistinguishable in that formulation. A small explicit machine over
  `SessionActivity` (states, permitted edges, and what each edge means to each consumer)
  would make that class of bug unrepresentable. Not done on that branch because it touches
  every status consumer at once and the feature did not need it.

- **A prompt can be cancelled by a boot flicker.** `cancelSupersededPrompts` drops a queued
  "Keep going" the moment a session reports `busy` or `waiting`, so a resumed `claude` that
  passes briefly through `busy` while loading its transcript loses its prompt. Deliberately
  conservative: the failure is a silent no-op, where the alternative failure is typing into
  work the user is already doing. If it proves common in practice, the fix is to ignore
  transitions until the session has been seen `idle` at least once — not to remove the
  cancel.

- **Two ticks inside one settle window could double-inject — FIXED.** `inject` now marks a
  tab in-flight (a private `injecting: Set<UUID>`) the moment its `sendKillLine()` goes out
  and releases it unconditionally in `onFinished`, `submit`'s own one-shot completion signal —
  not tied to any single `settle` call, since a drive may now settle more than once (codex's
  Return needs a hop of its own; see `CodexTextChannel.submit`). The original writeup here
  reasoned about same-caller re-entry only — the registry tick's ~500ms poll against a 120ms
  settle — and judged it safe. That reasoning did not cover the other caller: `rename()` runs
  off a direct keystroke with no interval to race against, so a rename landing inside a queued
  prompt's settle window (or vice versa) could still send a second Ctrl+U into a viewport the
  first settle was mid-comparison against. The guard now lives inside `inject` itself, so it
  covers both callers instead of being restated in each.

- **`restore()` blanks the activity it just read.** The `persist()` at the end of `restore()`
  runs while `statuses` is still empty, so every entry's recorded `activity` is immediately
  rewritten to nil and only repopulates as each `claude` re-registers. Semantically
  defensible — activity means "right now" — but it means a second crash inside the boot
  window loses the auto-resume queue, and the on-disk record is blank for the seconds when
  it is most interesting. Preserving it needs the store to hold the loaded values until the
  first real tick; deferred as more machinery than the fix it buys, and the terminating
  guard already covers the case that actually bit.

## From worktree/project pinning (2026-08-16)

A reported cwd now answers two questions separately: the transcript always follows it
(`Session.transcriptDirectory`), while the tab moves in the sidebar only into a project that
is already open. Design record:
`superpowers/specs/2026-08-11-resumed-conversation-pinning-design.md` §6.1 and §7.

- **Phantom worktree projects already in the sidebar are not migrated — deliberate.** Sessions
  that entered a worktree before this change left `…/.claude/worktrees/<name>` projects behind,
  and nothing folds them back into their parents. A migration would have to guess which real
  project each one belongs under and relocate live sessions between projects during launch, on
  a heuristic, to save a one-time click of the project close button. Ruled out rather than
  overlooked; do not re-derive it.
- **A plain `cd` into a directory that happens to be another open project still moves the
  tab.** The sidebar cannot tell "resumed into that project" from "changed directory into it",
  and an open project is the only available evidence that a path is a project rather than a
  subdirectory. The move is at least visible in the sidebar, and strictly rarer than the
  phantom-project failure the conditional rule replaced (no undo, though: dragging a session
  between projects is still refused by `SidebarReorder`). The alternative — never
  moving — was considered and rejected: a genuine resume into an open project is worth
  following.
- **`ConversationPin.resolve`'s `workingDirectory:` parameter was misnamed — FIXED, and the
  name was hiding a bug rather than just reading badly.** It was deferred once as a cosmetic
  multi-site rename. It was not cosmetic: since the split that parameter is fed, and echoes
  back, the tab's *transcript* directory, and `Resolution` returned the echo and a genuine
  report under one name. `applyRegistry` refiled a tab on that field, so a tick that named no
  directory at all — no rows, or a live row with an empty `cwd` — looked like a report of the
  tab's transcript directory, and a tab whose transcript sat in a worktree the user still had
  open as a project was silently refiled into it. Before the split the echo was the tab's own
  project and always compared equal, so the branch was immune by construction.

  `Resolution` now carries both: `transcriptDirectory` (reported, else the echo — always
  usable, never evidence) and `reportedDirectory: String?` (nil when nothing was reported, an
  empty `cwd` included). The parameter is `transcriptDirectory:`, and the refile branch reads
  `reportedDirectory` only. A call-site gate was rejected: it would have left the trap intact
  for the next caller, and `moveSession` re-trips it the moment a drag-to-project UI exists,
  since a move leaves `transcriptDirectory` alone and the next quiet tick would echo it back.

  `ClaudeSession.transcriptURL(sessionID:workingDirectory:)` deliberately keeps its label —
  it is a pure path encoder whose argument really is "the directory `claude` is running in",
  it has no fallback and so no echo, and renaming it is a separate, genuinely cosmetic pass.

## From the mobile companion design (2026-08-18)

- **`SessionStore`'s fleet state should be encapsulated so a write cannot skip the event log —
  designed, deferred, not scheduled.** The mobile companion replicates the fleet by shipping an
  event log to the phone, and that has exactly one failure mode: a mutation site that changes
  `repos`/`statuses`/`unreadIdle` without appending its event leaves every connected client
  silently and permanently wrong until the next reconnect. Nothing crashes and no existing test
  fails, and the symptom on the phone reads as a network bug rather than a missing line in the
  store. The fix is to move the three fields into a `FleetState` value type whose storage is
  private and whose every mutating method records — making the omission unwriteable rather than
  merely detectable. Affordable because those fields are already `@Published private(set)` and
  reads outnumber writes heavily (72 referencing lines, a minority of them writes), so only the
  writes move and every read site stays as it is.

  Deferred purely on sequencing: it rewrites every write site in `SessionStore.swift`, which is
  the file the agent-adapter work is most actively changing, with codex session creation,
  codex auto-resume, and the agent preferences UI still outstanding — each adding mutation
  sites. Do it **after** those land, so one pass covers the codex sites too. Full event sourcing
  (a pure reducer) was considered and rejected for now: it forces every method to split into
  pure state change plus side effects, and that ordering is load-bearing in `createSession`,
  where getting it wrong reintroduces the half-bound-tab bug the codex work spent commits
  removing. Design, API shape, and the migration order are in
  [specs/2026-08-18-fleet-state-encapsulation-design.md](superpowers/specs/2026-08-18-fleet-state-encapsulation-design.md).

  **Until it lands, the mobile work carries an assertion instead** — after each tick, in tests
  and `#if DEBUG`, that folding the emitted events over the previous projection equals a fresh
  projection of the store. That assertion is the only thing standing between a new mutation
  site and a stale phone; do not remove it before the encapsulation replaces it.

## Codex rollout observation (2026-08-19) — landed, with these residues

Codex observation now reads the files codex writes: a per-thread rollout `.jsonl` for turn
boundaries and, per codex account, that account's `session_index.jsonl` for renames (rekeyed
from one app-wide file by the 2026-08-19 accounts work — see the entry below). Spec:
[superpowers/specs/2026-08-19-codex-rollout-observation-design.md](superpowers/specs/2026-08-19-codex-rollout-observation-design.md).
Everything below was found by that branch's reviews, triaged, and deliberately not fixed.

### Fixed

- **`codex resume` failed against a live app-server on codex-cli 0.148.0 — FIXED.** Codex
  holds a writer lock on a thread, and the interactive TUI refused with `thread/resume
  failed: thread <id> already has an active writer (code -32600)`. Flight Deck keeps ONE
  long-lived app-server per codex account (a thread belongs to the process that created it)
  and then spawns `codex resume <id>`, which is exactly the refused shape — so codex tabs
  appeared unable to launch on 0.148. Reproduced directly in that production shape; the
  adapter was built against 0.142.4/0.147.0, and `~/.codex` now has a `thread-writer-locks`
  directory, so this looked like newer codex behaviour rather than a regression here.

  `thread/unsubscribe` is NOT the release: it answers `{"status":"unsubscribed"}` and the
  lock stays held. The fix is `CodexAdapter.prepare` issuing `thread/archive` then
  `thread/unarchive` on the same connection right after `thread/name/set` — that round trip
  unloads the thread (`thread/loaded/list` goes from `[<id>]` to `[]`) and releases the lock
  while the app-server stays alive, with no need to stop or restart it. See the comment at
  that call site in `Sources/FlightDeck/Agents/Codex/CodexAdapter.swift` for the full
  reasoning, including the archive-then-unarchive ordering hazard. Pinned hermetically in
  `Tests/FlightDeckTests/CodexAdapterTests.swift`, `CodexResumeTests.swift`, and
  `CodexLaunchFailureTests.swift`, and proven against a real app-server — a second connection
  successfully resuming the thread while the first stays up — by
  `CodexIntegrationTests.testPrepareReleasesTheWriterLockSoASecondConnectionCanResumeTheThread`.

### Worth doing

- **codex-cli 0.151.0 flipped the default thread-history contract from `legacy` to
  `paginated`, and Flight Deck now pins `legacy` explicitly** (`historyMode: "legacy"` on
  `thread/start`, gated by `CodexVersionProbe.supportsHistoryMode`'s 0.151.0 threshold, plus
  `capabilities.experimentalApi` at `initialize` — without it codex refuses the param). This
  keeps the `thread/start` does-not-persist / `thread/name/set` commits invariant the rest of
  the adapter relies on (see the doc comments in
  `Sources/FlightDeck/Agents/Codex/CodexAdapter.swift` and `SessionStore.swift`). But `legacy`
  is **deprecated upstream** — codex ships a `migrate-rollouts` command to move users off
  it — so this pin will need revisiting once `legacy` support is actually removed, at which
  point the adapter has to speak `paginated` for real (a rollout is not written until a turn
  is taken, so the commit-on-name invariant this whole area depends on goes away). Also
  untested: codex-cli 0.149.x–0.150.x, which sit below the `supportsHistoryMode` threshold
  and so receive no `historyMode` pin at all — if `paginated` was already default there, the
  same failure this fix addresses would reproduce, and `AgentLaunchError.prepareFailed`'s
  diagnostic (the `rolloutExists` guard in `CodexAdapter.prepare`) is what should report it
  rather than an opaque `-32600`.
- **`SessionStore.swift:1408` (`stack.adapter.historyMode = ...`) — the single line that makes
  production use the right history mode — is not covered by any test, hermetic or live.**
  Deleting it leaves all 1959 hermetic and 5 live tests green.
  `CodexIntegrationTests.testARestoredCodexTabReattachesAfterAStartCodexFailure` does NOT cover
  it: that test deliberately makes `checkOffMainActor` throw, so execution never reaches the
  assignment. The fix is to give `SessionStore.startCodex` an injectable probe seam — a `run:`-
  style closure threaded through to `CodexVersionProbe.checkOffMainActor` — plus a testing read
  of the adapter's `historyMode`, which would let two hermetic tests exist: "a 0.151.0 codex
  gets `legacy`" and "a 0.147.0 codex gets `nil`".
  Also worth noting for whoever eventually migrates off `legacy`: if codex ever answers
  `-32600 no rollout found for thread id <id>` for a RESTORED thread under `paginated`,
  `CodexAdapter.isThreadGone` will match on "no rollout" plus the echoed id and `rebind` will
  re-pin the tab onto a fresh empty thread — the exact loss `isThreadGone` exists to prevent.
  This is pre-existing and harmless while `legacy` holds (restored threads always have a
  rollout under `legacy`), but it needs handling before `paginated` becomes real.
- **`SessionStore.newSession` returns a `Session` it did not create** when the project's claude
  account no longer resolves. The refusal is real — nothing is filed, no surface exists, and
  `launchFailureReporter` tells the user — but the return value is an unfiled draft, because
  widening the signature to `Session?` would touch ~140 call sites that all treat it as total
  and act on nothing. The honest shape is `Session?` (or routing every UI creation through the
  fallible `createSession`, which is where `ProjectHeaderRow`'s "New Session" and the folder
  drop should probably go anyway); do it when one of those call sites next needs the answer.
- **`CodexRuntime`'s two `watcher.stop()` calls are unasserted, and investigation found no
  black-box test can currently fail against their removal** (`CodexRuntime.swift:44,53`).
  Both calls are followed immediately by the only strong reference to that watcher being
  dropped (a dict overwrite or a `nil`), so ARC deallocates it synchronously either way, and
  `WatchClock.fire()` already prunes a dead owner before ticking it (see
  `WatchClockTests.testDroppedOwnerIsPrunedWithoutStop`) — confirmed by temporarily deleting
  each `.stop()` call in turn and rerunning a real-`WatchClock` regression test against it,
  which passed both with and without the call. The calls stay defensive (a future retention
  elsewhere would need them), but closing this gap for real would need a production-only test
  seam to retain the replaced/detached watcher, which felt like more than this cleanup should
  add unasked.

### Not worth doing

- The captured rollout fixture bakes a temp probe path (and so a username) into the repo.
  Editing it would violate the fixture's own verbatim rule, and git authorship already
  discloses the same thing.
- `CodexProcessTransport.stop()` sends SIGTERM without awaiting exit. Theoretical, unobserved,
  and integration-test-only; a wait would need a timeout policy for no measured gain.

## From the fleet replication spine (2026-08-19)

- **The drift assertion is temporary and must not be removed** until the `FleetState`
  encapsulation designed on 2026-08-18 lands — see the section directly above, which this entry
  does not repeat. It is not diagnostics: it is the only thing standing between a mutation site
  with no matching `FleetEvent` and a client that is silently and permanently wrong.

- **"Mark as Read" exists as a store method and a phone command, but has no Mac menu item.**
  `SessionStore.markRead` is the method the phone's `markRead` command lands on, added there
  specifically because the spec's rule is that anything the phone can do the Mac's own UI
  should too — but `SessionSidebar`'s row context menu offers only "Mark as Unread". There is
  no way to mark a session read from the Mac short of selecting it (which clears the mark as a
  side effect of viewing). Small, and deliberately not in this plan's scope.

- **The listener restarts to pick up a key change** (`FleetService.reloadKeys`), which drops
  every attached client for the length of a reconnect. Acceptable because revocation is rare and
  a client reconnects on its own, but worth knowing before someone calls it on a timer.
  `FleetSocketServer.stop()` drains both the `attached` and `pending` connection sets, so a
  rotation that catches a device mid-handshake no longer orphans its socket — that was a real
  leak, found in review, and the `pending` set exists for exactly this call path.

- **`FleetSocketServer`'s safety rests on its queue being serial, which `init(queue:)` does not
  enforce.** Every current caller passes the `.main` default. A concurrent queue would compile
  without complaint and break two things that both assume single-queue confinement: the
  `resumed` guard in `start()`'s `bind` helper, a plain `Bool` read and written from the
  listener's `stateUpdateHandler` with no lock, and `FleetService`'s `onAttachedSlotsChanged` handler,
  which reaches into `MainActor.assumeIsolated` on the strength of that same assumption (see the
  comment at that call site). Nothing catches a non-serial queue at compile time; passing one
  would surface only at runtime, as either a data race or a trap.

- **`wait(for:)` deadlocks in a `@MainActor async` XCTest method under the headless harness.**
  It blocks the main actor's executor in place without suspending it, which starves the very
  main-queue callbacks — `FleetSocketServer` and `FleetClient` both default their `queue:` to
  `.main` — that the wait is blocking on: the socket frame never arrives and the expectation
  never fulfills. `await fulfillment(of:)` is a genuine suspension point, so the queue keeps
  draining while the test waits; `FleetServiceTests` uses it throughout for exactly this reason.
  It also costs roughly 100ms per call even when it works, which `wait(for:)` does not. A
  non-`@MainActor`-isolated test class is unaffected by any of this, which is what makes the
  failure confusing the first time it is hit.

## From pairing and the phone (2026-08-19)

Plan 2 (`docs/superpowers/plans/2026-08-19-fleet-pairing-and-ios.md`) built pairing, Bonjour
discovery, and `FlightDeckMobile` on top of the spine above. What its own reviews found and
did not fix:

- **Paired secrets live in `UserDefaults` on the Mac** (`Preferences.pairedDevices`, added in
  Task 3) — recorded under "Deliberate choices worth remembering" above, which this entry
  does not repeat.

- **A key change restarts the listener**, dropping every attached client for the length of a
  reconnect — recorded in the section directly above this one (`FleetService.reloadKeys`),
  which this entry does not repeat.

- **Bonjour resolution, roaming and off-LAN reachability are manually verified only.** There is
  no automated coverage and there cannot be on one machine with one network interface — the
  twelve-item checklist in [docs/MOBILE.md](MOBILE.md) is what stands in for it.

- **No relay**, so reaching the Mac from off-LAN still needs a VPN — that half is unchanged.
  What changed, per `docs/superpowers/specs/2026-08-25-off-lan-endpoint-discovery.md`: the VPN
  address is no longer merely a candidate designed for. It is packed as a second endpoint in the
  pairing code alongside the LAN one, and refreshed on every connect over `mac.endpoints` — see
  [docs/NETWORKING.md](NETWORKING.md), "The endpoint refresh" and "Two endpoints, not more" —
  so a code scanned once keeps working after the tailnet address underneath it moves.

- **"Neither documented fallback was needed" — WRONG, corrected 2026-08-20.** This entry
  originally claimed `sec_protocol_metadata_access_pre_shared_keys` "genuinely yields" the
  PSK identity that actually negotiated a given connection, "verified by test." It does not,
  and whatever verified it was not exercising the case that matters: with two or more keys
  registered on one listener (i.e. two or more paired devices), the closure fires once per
  *configured* key on every connection, overwriting a local variable each time, so
  `FleetSocketServer.slot(of:)` returns whichever key was registered **last** — for every
  connection, regardless of which device actually shook hands. `attachedSlots()` (a `Set`)
  then collapses two genuinely distinct attached phones into one slot. Full writeup, repro,
  and status in "PSK slot misattribution with 2+ paired devices" below — this bullet is kept,
  corrected in place, so nobody re-reads the old claim as settled.

- **`FleetSocketServer.start()` cannot assert `dispatchPrecondition(.onQueue(queue))` as a
  first line the way `stop()`/`broadcast()` and `FleetConnector`'s entry points do.** Tried
  during the final review pass, and it trapped every time, `@MainActor` callers included:
  `start()` is a plain `nonisolated async` method, and Swift's concurrency runtime schedules a
  bare `await` call to one of those onto the default global executor regardless of the caller's
  queue — and, less obviously, resuming a `withCheckedContinuation` from inside `queue.async`
  does not make the *rest* of the async function's body keep running on `queue` either, since
  that resumption is scheduled by the task, not by whichever GCD queue happened to call
  `resume()`. The fix that landed: `start()` now dispatches its own body onto `queue` via
  `queue.async`, bridged back to `async`/`await` by one outer continuation, rather than
  asserting the caller already put it there — see the doc comments on `start()` and `bind(...)`.
  `stop()` and `broadcast()` are synchronous and unaffected by any of this; they keep the
  literal `FleetConnector`-style assertion as their first line.

- **The phone persists `lastSeq` on every applied frame**, deliberately: with the keychain item
  updated in place there is no write window, and the event rate is bounded by the Mac's
  activity filter and poll interval to roughly two per second per session. The cost that is
  real and unmeasured is that each write is a synchronous `securityd` round-trip on the
  connector's queue — which defaults to `.main`, the thread drawing the fleet list. If this
  ever shows up as scroll hitching, the fix is moving the write off the main queue, not
  throttling it.

## From closing the review gaps (2026-08-20)

Two small gaps left by the final review of the pairing branch: a missing regression test for
`onAttachedSlotsChanged`, and a false "zero diagnostics" claim about the iOS build. Closing the
first surfaced a third, unrelated finding serious enough to record here rather than only in a
commit message.

- **`FleetSocket.swift` has five real Swift 6 concurrency warnings — verified, not
  hypothetical.** `Sources/FleetKit/FleetSocket.swift:34,47,58,58,68` — "capture of \<param\>
  with non-Sendable type ... in a '@Sendable' closure" at 34 (`onError`), 47 (`onEnd`), 58
  (`onFrame`), 68 (`type`), plus a second, distinct warning also at 58 ("capture of
  non-Sendable type 'Frame.Type' in an isolated closure"). Confirmed by forcing a recompile of
  just that file (`touch` + `xcodebuild -scheme FleetKit build` / `-scheme FleetKitiOS -sdk
  iphonesimulator build`) — both targets emit the identical five warnings at the identical
  lines. Not a regression from this branch: `FleetSocket.swift`'s last commit is an ancestor of
  master, and type-checking it at `c590087` and `ba78b7e` gives byte-identical output.

  Why nobody noticed: `./scripts/build.sh` and `./scripts/build-ios.sh`, run normally, see
  these targets already up to date in DerivedData, so the compile task for this file is
  skipped — "the build is clean" was never a claim either script could actually support as
  normally invoked, only an artifact of incremental builds. `touch` the file, or clear
  DerivedData, to see them.

  Not urgent: `FleetSocket` is queue-confined the same way `FleetClient`/`FleetSocketServer`/
  `FleetConnector` are (`@unchecked Sendable`, every touch on one queue), so these are
  compiler noise about a real discipline the code already has, not a live data race. The shape
  that resolves them is already in the tree: `QRScannerController` in
  `Sources/FlightDeckMobile/PairingScreen.swift` moves the non-Sendable capture state
  (`AVCaptureSession`/`AVCaptureMetadataOutput`) onto its own private `@unchecked Sendable`
  reference type (`CaptureResources`) and captures *that* — a `Sendable` value — across the
  `@Sendable` boundary instead of the non-Sendable types directly. `FleetSocket.send`/
  `.receive` would need the same move for `onError`/`onEnd`/`onFrame`/`type` before any of the
  four callers'-worth of closures would type-check clean.

- **PSK slot misattribution with 2+ paired devices — FIXED (2026-08-20), writeup kept for the
  reasoning trail.** Found while writing the `onAttachedSlotsChanged` two-device regression test
  the review asked for. Corrects the "Neither documented fallback was needed" bullet directly
  above (2026-08-19 section); this is the full writeup that bullet points to. What the fix
  turned out to be is at the end of this entry.

  `FleetSocketServer.slot(of:)` reads a connection's PSK identity via
  `sec_protocol_metadata_access_pre_shared_keys`. That call's own header doc says it returns
  "the PSKs supported by the local instance" — verified here to mean *every* PSK configured on
  the *listener*, not the one a given peer's handshake actually negotiated. With one key
  registered (every shipped test, and the common case of one paired device) that distinction is
  invisible: there is only one PSK to enumerate. With two or more, the closure fires once per
  configured key for every connection and overwrites a local variable each time, so
  `slot(of:)` returns whichever key was registered **last**, for every connection, regardless
  of which device actually shook hands. `attachedSlots()` (a `Set`) then collapses two
  genuinely distinct attached phones into one slot.

  Reproduced cleanly: two keys registered on one listener, two real `FleetClient`s connecting
  **sequentially** — after only the first client (`firstKey`) attaches, the server's reported
  slot set already reads `[secondKey.slot]`, not `[firstKey.slot]`. The handshake's
  cryptography itself is unaffected — each client authenticates against its own secret
  correctly; only the server's readback of *which* key negotiated is wrong.

  Not a regression from this branch: `FleetTLS`'s use of
  `sec_protocol_metadata_access_pre_shared_keys` predates the `onAttachedSlotsChanged` fix
  under test, introduced in `45f1221`. It is a real production concern, not a test-only
  artifact — `FleetService.start()` passes every currently-paired device's key to
  `server.start(keys:)`, so any Mac with 2+ paired phones is affected today: the Devices tab
  cannot reliably tell two attached phones apart, and a disconnect can update or clear the
  wrong slot's badge.

  **The fix, and the API that turned out to do the job.** The second of the two sketched
  directions was right, and the doubt attached to it here ("a client-hint API, so this
  direction is unconfirmed") was wrong.
  `sec_protocol_options_set_pre_shared_key_selection_block` is documented from the client's
  point of view (`SecProtocolOptions.h:406-420`, "when the client must choose a PSK identity
  given a hint from its peer"), but installed on *listener* options it fires once per incoming
  connection with the hint carrying the identity the **client** offered — measured against a
  real two-key listener, not inferred. The `sec_protocol_metadata_t` it is handed is the same
  object the connection later exposes as `NWProtocolTLS.Metadata.securityProtocolMetadata`
  (pointer-identical, also measured), so the recorded identity can be looked up per connection.
  `FleetPSKIdentities` in `Sources/FleetKit/FleetTLS.swift` is that record;
  `FleetSocketServer.slot(of:id:)` reads it and caches the answer per connection.
  `sec_protocol_metadata_access_pre_shared_keys` is no longer used for attribution. The client
  never names its own slot, so the other sketched fallback — a nonce/HMAC round trip in `hello`
  — was not needed, and neither was any protocol change.

  Authorization is untouched, and that was checked rather than assumed: with the selection block
  installed, a *paired* identity presented with the wrong secret is still refused (`bad MAC`,
  -9846) and an unregistered identity is still refused (`unknown PSK identity`, -9864). The
  identity is a claim; the PSK remains the credential. Guarded by
  `Tests/FlightDeckTests/FleetSlotAttributionTests.swift` (two keys, two real `FleetClient`s),
  which fails against the old implementation on all three tests.

  **The test-host `SIGABRT`: investigated, and the evidence says it is not ours.** A fuller
  version of the reproduction above — two clients, one disconnecting after both are attached —
  twice produced a `SIGABRT` ("freed pointer was not the last allocation") during XCTest's
  tearDown, crashing the whole `xctest` process (reports under
  `~/Library/Logs/DiagnosticReports/xctest-2026-08-20-1450*.ips`). Re-examined 2026-08-20:
  the faulting stack is `_swift_task_dealloc_specific` ->
  `XCTSwiftErrorObservation._observeErrors(in:)` -> `-[XCTestCase
  _performTearDownSequenceWithSelector:]`, entirely inside XCTest's async-tearDown machinery.
  **No FleetKit, FlightDeckTests or Network.framework frame appears on the faulting thread or
  on any other thread in either report**, and the assertion is the Swift *task* allocator's
  LIFO check, not a heap free — memory sockets never touch. Attempts to reproduce it: the
  two-client attach/attach/disconnect scenario run 25x in isolation, 10x alongside every other
  socket test class in one process, and in four further shapes (a red assertion, a timed-out
  expectation, tearDown racing the drop, stopping the server with both attached) — against both
  the fixed and the *unfixed* server, ~90 test processes in all. Zero aborts; no new crash
  report was written. So it is treated as an XCTest harness artifact, not a use-after-free in
  `FleetSocket`/`FleetClient`, and the two-device disconnect test is now checked in
  (`testDroppingOneDeviceLeavesTheOtherOnItsOwnSlot`). Not *proven* absent — an intermittent
  harness bug that has not recurred cannot be — so if it ever resurfaces, the thing to capture
  is the fresh `.ips`: a FleetKit frame appearing in one would overturn this reading.
## Agent accounts (2026-08-19) — what the work left behind

Spec: [superpowers/specs/2026-08-19-agent-accounts-design.md](superpowers/specs/2026-08-19-agent-accounts-design.md).
An account is a login, identified by its config directory (`CLAUDE_CONFIG_DIR` /
`CODEX_HOME`); every observation root that used to be an app-wide constant now derives from
the account a session runs as. Three things this deliberately did not build:

- **Relocating an account is blocked while any of its sessions are open — a refusal, not a
  migration.** `PreferencesStore.relocateAccount` only rewrites the stored `home`; it never
  moves a file. The guard that makes this safe is the same one `canRemove` uses for delete
  (`AccountsSection.canRemove`, `Sources/FlightDeck/Preferences/UI/AccountsSection.swift`): an
  account with a tab bound to it (`boundAccountIDs`) cannot be relocated either, so there is no
  window where a live tab's transcript/registry watcher is pointed at a home nobody told it
  about. There is no data-migration path (copying transcripts, re-pointing an in-flight
  watcher) — the user closes the account's tabs first, or does not relocate it.
- **"Scan for Accounts…" is the only way to pick up a home created after first launch.**
  `Preferences.migrateAccountsIfNeeded` (`Sources/FlightDeck/Preferences/Preferences.swift`)
  discovers sibling account directories exactly once, on first migration — deliberately not a
  re-scan on every launch, because a re-scan would resurrect an account the user removed. A
  `~/.claude-something` created afterwards (a new login added on the machine after Flight Deck
  first ran) is invisible until the user opens Preferences → Accounts and runs "Scan for
  Accounts…" by hand.
- **A typed account Location is not tilde-expanded.** `AccountDraft.trimmedHome` builds the
  home with `URL(fileURLWithPath:)` on the raw text, so a hand-typed `~/.codex-work` resolves
  against the process working directory rather than `$HOME` — it then passes `validate` as
  vacant and a bogus `./~/.codex-work` gets created. Not reachable through `Choose…`, which
  hands over a real URL, and not reachable from the derived default. The only expansion in the
  codebase is `FlightDeckApp.stateDirectory`'s; when this is fixed the expansion belongs in
  `trimmedHome` so `validate` inspects the same directory Add creates. Noted here because the
  one place that *did* expand a tilde in a home path — `CodexNameWatcher`'s read of Flight
  Deck's own `CODEX_HOME` — was deleted by this work, and with it the only test for it.
- **Codex's `-p` config profiles remain unimplemented, and are a different axis from
  accounts.** `codex -p <name>` layers `$CODEX_HOME/<name>.config.toml` over one `CODEX_HOME` —
  it is a config profile inside one login, not a second login. The design spec names this
  explicitly (§2, §7.5 "Deferred") as a future `CodexThreadOptions` field; nothing in this work
  reads or writes a `-p` profile, and an account switch does not change which profile (if any)
  a codex thread would use.

## Where accounts and the fleet meet (2026-08-20, from merging the two)

- **A phone cannot tell which login a session runs as, and that is the decision, not an
  oversight.** An account is a config directory, so it stays off the wire entirely — see
  `docs/ARCHITECTURE.md` § "Fleet replication" and `FleetAccountEmissionTests`. If a client
  ever needs to *distinguish* two logins visually, the thing to replicate is a stable opaque
  handle minted for the wire plus the account's display name — never `AgentAccount.id` (it is
  the key to a home path) and never the home itself.

- **`accountMismatchedSessionIDs` is sidebar-only and deliberately not replicated.** It is
  derived from preferences (which account a *project* would pick today) rather than from
  `repos`/`statuses`/`unreadIdle`, so it changes with no `SessionStore` mutation and therefore
  with no `FleetEvent` — replicating it would mean either a preferences observer feeding the
  event log or a field that silently goes stale. Neither is worth it for a warning badge, but
  a client that grows one will need the first.

- **The per-account registry merge is not under the drift check.**
  `SessionStore.applyRegistry(_:from:)` — which unions every account's last scan before
  committing statuses — is private and only reachable through a real `SessionStatusWatcher`,
  so no test drives it with a replicator attached. It funnels into the same
  `applyRegistry(_:)` that `applyRegistryForTesting` does, which *is* covered, so the emission
  itself is pinned; what is not pinned is the merge deciding *which* rows reach it. A seam for
  the per-account entry point would close that.

## Pairing crypto foundation (2026-08-21)

- **`SPAKE2SessionTests` has no fixed test vector, and there is no specification for one to
  conform to — this vendored BoringSSL SPAKE2 is not CFRG SPAKE2.** Three divergences, all
  read from `vendor/boringssl/crypto/curve25519/spake25519.cc`: its `M`/`N` points are
  BoringSSL's own generated constants (line 47, "These points and their precomputation tables
  are generated with..."), not RFC 9382's published ones; `disable_password_scalar_hack`
  (checked at line 400) is a unilateral fix for a BoringSSL bug that is baked into the wire
  format, not an interop option; and the transcript hashes `password_hash` (SHA-512 of the
  password, line 374) rather than the derived scalar `w`, with cofactor multiplication folded
  in — see `update_with_length_prefix` and the final `SHA512_Final` around lines 451-518.
  SPAKE2+ (RFC 9383, which does ship test vectors) is not in this submodule pin either.
  Separately, `vendor/boringssl/crypto/curve25519/spake25519_test.cc` line 29 confirms no
  vector was ever added upstream ("TODO(agl): add tests with fixed vectors once SPAKE2 is
  nailed down"), and `SPAKE2_generate_msg`'s public API gives no way to fix the ephemeral
  scalar from outside, so even a hypothetical vector would not be drivable through
  `SPAKE2Session`.

  This means a fixed vector would not be validation — a *conforming* implementation would not
  interoperate with BoringSSL's SPAKE2, and a vector conforming to BoringSSL's variant would
  not check anything against a specification, because there is no specification for this
  variant. The property that matters here is **agreement, not conformance**: both ends of a
  pairing exchange run this same BoringSSL, so what needs proving is that this wrapper's two
  ends agree with each other, which `SPAKE2SessionTests` already does.

  The genuine residual risk is narrower than "is the algorithm right" and sits in this
  wrapper's marshalling, not BoringSSL's math: a bug that swapped `.initiator`/`.responder`, or
  the two name arguments to `SPAKE2_CTX_new`, would be wrong identically on both sides and pass
  every round-trip test. **This entry previously said a cross-process macOS-against-iOS exchange
  was what would close that. That was wrong.** Both ends compile the same `FleetKit`, so a
  consistent swap is applied on both sides of the wire and survives a cross-process test exactly
  as it survives an in-process one. Demonstrated rather than argued: two mutants — roles
  swapped, and names passed swapped — each pass all 17 SPAKE2 and `PairingSecrets` tests.

  What closes it is a second implementation of the *caller*, not a second process.
  `testTheWrapperAgreesWithTheRawCAPIAboutRoleAndNameOrder` drives one side through the raw C
  API with a literal `spake2_role_alice` and the argument order `curve25519.h` declares, the
  other through `SPAKE2Session`, and asserts the derived keys agree. The raw side is written
  from the header rather than from the wrapper, so agreement pins the wrapper's mapping to
  BoringSSL's own convention. Both mutants fail it. **Closed, in process.**

  Worth recording what a swap would actually have cost, because it is less than the original
  wording implied: a *consistent* role or name swap is pure relabelling. Both names still reach
  the transcript, still in a fixed order, still distinguishing one device from another — so such
  a wrapper would be unconventional, not insecure. The residual risk here was smaller than we
  said, and is now pinned anyway.

  A cross-process macOS-against-iOS exchange still belongs in the plan that wires pairing to a
  socket, but for **caller-side asymmetry** — the two ends disagreeing about which is the
  initiator, about the names they pass, or about how they assemble the transcript — which is the
  thing that plan can genuinely get wrong and which no single-process test constructs.

  Revisit if either upstream BoringSSL lands fixed vectors, or the vendored submodule moves to
  a version carrying SPAKE2+ (RFC 9383).

- **The spec's test-vector requirement is now amended, not silently dropped.**
  `docs/superpowers/specs/2026-08-21-short-pairing-code-design.md` §5 originally required
  validation "against published test vectors, not round-trips," on the sound reasoning that a
  round-trip only proves the two ends agree with each other, not with the specification. The
  finding above is that the requirement was never satisfiable for the reason just given — there
  is no specification this variant conforms to — so §5 now carries the finding inline as an
  amendment rather than having the sentence quietly disappear for a later reader to wonder
  about.

- **Swift-side key buffers are not scrubbed.** `SPAKE2Session` reads key material into a Swift
  `[UInt8]` and returns it as `Data`; `PairingSecrets` holds two `SymmetricKey`s and a
  transcript. None of that is zeroed on the way out — Swift has no reliable way to, since the
  compiler is free to copy a value anywhere and eliding a final write to memory that is about to
  be freed is a legal optimisation. BoringSSL's own side is clean (`SPAKE2_CTX_free` cleanses
  before `OPENSSL_free`), so this is the Swift half only. It matters if the process is core-
  dumped or swapped between a pairing exchange and its next collection, which for a foreground
  Mac app during a 2-minute window is a narrow target. Revisit if pairing material ever
  outlives a window, or if key handling moves anywhere long-lived; `CryptoKit`'s
  `SymmetricKey` already zeroes its own backing store, so the exposure is the intermediate
  `Data`/`[UInt8]` buffers rather than the keys themselves.

- **BoringSSL is pinned to a tag and updated by hand; nothing watches upstream for security
  fixes.** `BORINGSSL_TAG` in `scripts/build-boringssl.sh` names `0.20250114.0`, and the script
  refuses to build if the submodule has drifted off it — but moving the pin forward, including
  for a CVE, is a human noticing and doing it deliberately. This is the same standing
  obligation `vendor/ghostty`'s pin already carries; it is worth saying plainly here rather than
  leaving it to be rediscovered the day a BoringSSL advisory lands.

- **The vendoring is a submodule, not a committed artifact — a committed `BoringSSL.xcframework`
  was tried first, at 54 MB, and reverted the same day** (fda5c22, then 8f36b33). The tradeoff
  a committed artifact bought was one less local build step; what it cost was 54 MB of binary in
  every clone and a second vendoring pattern next to `vendor/ghostty`'s submodule-plus-build-
  script one, for no reason other than that BoringSSL's build happened to be written second.
  `vendor/boringssl` is now a submodule pinned to the tag above, and
  `scripts/build-boringssl.sh` builds it into the git-ignored `vendor/boringssl-artifacts/` —
  the same shape `scripts/build-libghostty.sh` already uses, so there is one build pattern to
  know instead of two, and upstream stays a live submodule rather than a snapshot nobody
  re-pulls.

- **A fresh clone now needs a second submodule-and-build pair before anything builds.** Same
  shape as libghostty, one more of them: `git submodule update --init vendor/boringssl` then
  `./scripts/build-boringssl.sh`, in addition to the existing `vendor/ghostty` /
  `build-libghostty.sh` pair. `docs/BUILD.md`'s "From a fresh clone" section and its
  "Worktrees" section (a new worktree has neither artifacts directory populated, for the same
  git-ignored reason) both now say so.

## From the typed pairing code (2026-08-22)

Two plans — `docs/superpowers/plans/2026-08-21-pairing-channel.md` and
`docs/superpowers/plans/2026-08-21-pairing-ui.md` — turned the SPAKE2 foundation above into a
twelve-character code a user can type, over a listener that exists only while a window is open.
What they left behind, deliberately unfixed:

- **The QR payload has no integrity check, so a corrupted one decodes to a *wrong key* rather
  than being refused.** `PairingPayload.init(decoding:)` validates the record's shape — the
  `FD2-` prefix, digits-only version, the version byte repeated inside the body, both name
  lengths, and `cursor == bytes.count` — and none of that reaches the 32 bytes of secret in the
  middle. A single flipped bit in those 32 decodes cleanly into a different, well-formed key.
  The phone stores it, dials the fleet listener, and the handshake is refused *by silence*
  (Apple drops a mismatched PSK identity rather than sending an alert), so the phone reports
  something that looks like a network problem and the Mac logs nothing at all. Diagnosable from
  neither end.

  This is not new — v1's base64url'd JSON had exactly the same property — and it is not what a
  QR actually fails at: correction level `M` either reconstructs a camera misread or refuses to
  decode, so landing a corrupted-but-well-formed record on the phone takes deliberate
  corruption or a generator/scanner bug, not glare. That is why it has never bitten, and why
  this is recorded rather than fixed. **A one-byte checksum over the record is the only thing
  that closes it** — computed across every preceding byte, checked before any field is read,
  reported as `.malformed`, which the phone already renders as "That code is damaged. Show a
  new one on your Mac." It costs two base32 symbols and a version bump, and a version bump is
  cheap here because codes live 120 seconds: there is no installed base of QRs to migrate.
  Nothing weaker closes it, because shape validation cannot see into a secret by definition.

- **A peer that speaks holds one of four pairing slots for 30 seconds, and no deadline value
  eliminates that.** `PairingListener.maxPending` is 4; `exchangeDeadline` is 30s. The *silent*
  peer is already handled — `firstFrameDeadline` evicts a connection that has said nothing in 5
  seconds *after its socket became usable*, and `handshakeDeadline` gives it 10 to get that far,
  which is what makes the long deadline reachable only by a peer that spoke. What
  remains is the peer that speaks: one valid `pake` frame is a curve25519 point, which anyone
  can generate against any password, and it earns the full 30 seconds. Four of those, renewed,
  keep the legitimate phone refused at `accept`'s cap guard for the length of a window.

  It is worth being exact about how little that buys. It costs the attacker no attempts (only a
  mismatched `confirm` charges the three-guess budget) and yields no information (SPAKE2 gives
  one online guess per exchange and no offline path). So this is **availability only, LAN-local,
  and it denies only the typed path** — a phone pairing by QR never touches this socket at all;
  it dials the fleet listener with the key the code carried, out of that listener's own 16-slot
  pool. The user's way out is the QR, which is one of the reasons the typed path is documented
  as the fallback rather than the primary. Lowering `exchangeDeadline` narrows each slot but
  cannot remove a slot reachable by legitimate-looking work, and dropping it below
  `PairingInitiator.exchangeTimeout` (8s) would make the Mac the side that gives up first on a
  slow-but-live phone. What would actually close it is per-source accounting — a cap per peer
  address rather than per listener — and that is a different mechanism, worth its own slice only
  if anyone ever sees this happen.

- **Two code comments are now known to be wrong, both found by mutating the thing they
  describe.** Recorded so nobody re-derives them; neither is corrected in the source yet, and
  each is a one-line fix.
  - `FleetModel.connect()` says that assigning main-actor state from a `FleetConnector` (or
    `PairingRunner`) callback "is an error the compiler cannot see past on its own". It is not:
    removing `MainActor.assumeIsolated` from `pair(code:)`'s `onProgress` still **builds** under
    Swift 6, with the build log confirming `FleetModel.swift` was recompiled under
    `-swift-version 6`. A non-`@Sendable` closure literal formed in a `@MainActor` context
    inherits that isolation, so the compiler never needed the assumption. The annotation is a
    **runtime tripwire, not a compile-time necessity** — it traps loudly rather than corrupting
    state if either type is ever handed a queue other than `.main` — which is a good reason to
    keep it and not the reason the comment gives.
  - `PairingCodeView`'s typed-code comment says uppercase "buys nothing in the QR, where `FD`
    and `fd` measure the same 39 modules". Both numbers are stale: 39 was a CoreImage *extent*
    read as a module count, and re-measured on the same payload `FD2-<body>` is **45** modules
    against **53** for the same body lowercased behind `fd2-`. The case is worth 8 modules after
    all. The conclusion the sentence supports — uppercase is kept for the *reader*, because
    Crockford base32 is only unambiguous in one case — is unaffected, which is why no code
    changed; `PairingPayload.prefix`'s doc comment carries the corrected measurements.

- **`FleetSocketServer`'s sixteen pending slots are not all authenticated, and the comment
  claiming they were is now corrected rather than made true.** `maxPending` read "each has
  completed a TLS-PSK handshake — it cannot be a stranger". That holds for the entries past
  `.ready` and not for the rest: `pending` is filed in `accept`, which fires when TCP connects,
  so anyone who can open a socket to the Mac takes a slot for `handshakeDeadline` — 10 seconds
  since the deadline split, up from the 5 `authDeadline` used to give them. Sixteen sockets at
  1.6 connections a second is what it takes to keep a real phone refused at `accept`'s cap
  guard.

  Same shape as the pairing pool above and the same verdict: **availability only, LAN-local**,
  it costs the attacker nothing and yields nothing, and the deadline cannot be shortened past
  `FleetConnector.raceTimeout` (8s) without making the Mac the side that hangs up on a
  slow-but-live phone — which is the bug the split exists to fix. It is also milder here than
  there: the pairing pool is 4 and closes a window the user is watching, this one is 16 and only
  delays a reconnect that retries on its own backoff. What closes it is the same thing —
  per-source accounting, a cap per peer address rather than per listener — and it is worth
  building once, for both listeners, if either is ever seen to happen.

- **The Mac's pairing sheet says the same thing three times.** The warning paragraph ends "It
  expires in 2 minutes.", the countdown under it reads "Expires in 1:47", and the typed-code
  block ends "Only works on this Wi-Fi network." Every line shipped for its own reason and none
  of them is wrong; together they read as a sheet that does not trust the user to have read the
  line above. An editing pass, not a defect — and the right time to do it is alongside the
  596pt-sheet-on-a-560pt-window question in [docs/MOBILE.md](MOBILE.md), since cutting a line is
  also the cheapest way to lose the 36pt overhang.

## From the session timeline screen (2026-08-23)

- **A timeline item is capped at 64 KB and a page at 128 KB.** A file read larger than the item
  cap is truncated, with the shortfall stated on the row (a `scissors` chip) and in full on the
  detail screen ("Showing the first 584 bytes of 69 KB"). The alternative — a second round trip
  fetching one item whole — needs an offset index the transcript readers do not build, and
  64 KB covers essentially every command output. Revisit if "open it on your Mac" turns out to
  be a common answer rather than a rare one.

- **An open session screen polls at 1.5s while the session is busy.** History is pulled, not
  pushed (spec §6), and the Mac emits activity events only on genuine transitions, so a long
  busy turn signals nothing in the middle of it. A push channel would need per-connection
  subscription state in `FleetSocketServer` and a northbound frame outside the `seq` space;
  that is a real design, not a tweak, and the poll is cheap enough that it has not earned one
  yet.

- **"Is the reader at the live edge" is inferred from a 1pt sentinel row.** `follow` needs to
  know whether the end of the conversation is on screen, and on iOS 17 there is no scroll
  geometry to ask — `onScrollGeometryChange` and `defaultScrollAnchor` on a `List` are both 18+.
  So a zero-height trailing row's `onAppear`/`onDisappear` carries it. It is a real signal and
  it is coarse: a row taller than the screen between the reader and the sentinel reads as "not
  at the bottom" even when the reader is following along. Worth replacing with scroll geometry
  the moment the deployment target moves to 18.

- **A tool card shows six lines of output and three of input, and the numbers are taste.** They
  were chosen by rendering a real conversation and looking — enough to recognise a result,
  little enough that one `Read` does not bury the turn around it — not measured against
  anything. If a reader ends up tapping through on every row, they are too small.

- **`layer.render(in:)` cannot see a programmatic scroll.** Recorded in
  [docs/MOBILE.md](MOBILE.md) beside the technique itself, because the failure looks exactly
  like the `drawHierarchy` trap it replaced: several different screens coming back as one
  identical blank PNG. Anything that has to be verified *after* a scroll needs
  `xcrun simctl io <udid> screenshot` and a window attached to the app's own `UIWindowScene`.

## Answering prompts from the phone (2026-08-24) — three gaps, accepted on purpose

From `docs/superpowers/plans/2026-08-24-answering-prompts-from-the-phone.md`. All three are
scope decisions, recorded so that **disagreeing with one is a change to a decision rather than
the discovery of a bug**. Each is argued rather than apologised for, because each was reached
by ruling out the alternative and not by running out of time.

- **A paired phone can approve a tool in a tab nobody is looking at.** The only Mac-side signal
  that it happened is the terminal moving — the selection travelling to a row and a Return
  landing on it. There is no per-tab opt-in ("this session may be answered remotely"), no
  notification, and no allow-list of which tools may be approved from a pocket. That is
  deliberate, and the reasoning is that a companion which must be confirmed on the Mac is not a
  companion: the whole case for the feature is the person who is not at the desk. What
  *changed* here is not the blast radius but **who decided** — a typed message is a request the
  agent may refuse, and everything dangerous it leads to still stops at a permission prompt,
  whereas a permission decision **is** the stopping point and there is no layer under it. The
  control the spec names is the only one shipped, and it is the right shape for this: **pairing
  is all-or-nothing and revocation is immediate**, with Settings → Devices showing which device
  is attached while it does this. If per-tab consent is ever wanted, it is a new mechanism with
  its own state, not a flag on this one.

- **The permission card cannot show the dialog's own wording, and shows the tool call
  instead.** Claude assembles a permission dialog's text in its TUI at display time, out of the
  live permission rule set — it exists in no file, no transcript record and no hook payload, so
  there is nothing for Flight Deck to read and nothing to put on the wire. The card is built
  from the tool call itself, which the phone already has **whole** from the history channel:
  the tool's name, and its entire input. So a Bash approval on the phone shows the full command
  where the terminal shows a one-line summary — the card is arguably *more* legible than the
  dialog it is standing in for, not less. What it costs is exactness: the card cannot promise
  that the words on the phone are the words on the Mac. The two are derived from the same call
  by different renderers, and if claude ever adds a warning to its own wording, the phone will
  not carry it. That is the trade, and it is the reason Deny leads on the card.

- **There is no case for "Yes, and don't ask again for X in Y", and that is a security
  property rather than a missing feature.** Claude's dialogs can put a durable grant in their
  middle rows — a rule that outlives the tap, written from a pocket, off a label a fixed-width
  terminal has wrapped. **It is structurally unreachable from the phone, twice over.**
  `PromptAnswer` has no case that names one, so there is no index a client could send and no
  button the card could draw; and the Mac never offers one, because `SessionStore.answerPrompt`'s
  `.allow` arm targets the dialog's first row and confirms it is there before pressing Return.
  A phone cannot widen its own future authority — the property is that, stated once.

  Worth recording honestly: **the captured Bash dialog in claude 2.1.241 has only two options
  and no such row at all** (`Yes` / `No`; the three-option shape exists on `Write`, whose middle
  row is accept-edits mode rather than a durable per-directory grant). So this property
  currently guards a case that did not arise in the dialogs anyone has looked at. It is kept
  because the ones that do arise are exactly the ones nobody will notice arriving: a claude
  release that adds a grant row to Bash needs no change here to be safe, and a design that had
  merely *avoided* the row by index would have silently started approving it.

These three are what the feature deliberately does **not** do. What it does do, and what no
automated test can watch it doing, is checked by hand: [docs/MOBILE.md](MOBILE.md) items 42-50,
which are the only cover the three untestable parts have — a key event reaching a real surface,
`.allow` finding the first row, and the status-file/transcript write race.

**Two things this work discovered that outlive it**, both about verification rather than about
the feature, and both written up where someone will hit them rather than here:

- **`xctest -XCTest FlightDeckTests/SomeClass` runs zero tests and reports success**, so a
  mutation "verified" through it is not verified at all. The working spelling and the measured
  0-versus-21 are in [docs/AGENT-OPERATIONS.md](AGENT-OPERATIONS.md) §5.
- **`layer.render(in:)` returns a blank image for a `List` that has scrolled** — hit a second
  time here, by the whole-screen render of the prompt card, and a longer settle changed nothing.
  The entry above this one records the rule; the working route (a window on the app's own
  `UIWindowScene` held across an `xcrun simctl io … screenshot`, with the two-file handshake
  that makes it possible) is in [docs/MOBILE.md](MOBILE.md) beside the technique.

## Detached session persistence (2026-09-07), carried forward from Phase 1

`fd-abduco` (`vendor/fd-abduco/`) is a vendored fork; all four items below were flagged in
Phase 1's own review and were judged unreachable from Phase 2's paths, which is why they were
deferred rather than fixed alongside the daemon wiring. The first was not unreachable.

- **Replay backpressure: `write_all` busy-spins on `EAGAIN` — FIXED (2026-11-14).** It was
  reachable: a release swap re-attaches every tab at once, and a slow surface drains a 4 MiB
  replay for minutes, during which the daemon forwarded no input. It cost a phone prompt and
  deadlocked a pair outright; see "A phone prompt typed during a reattach replay was never
  submitted" at the top of this file. The fix is the one proposed below. The original entry:
  `server.c`'s attach-time replay
  (the loop that hands a newly-attached client the captured `FdOutlog` history, one packet at a
  time via `server_send_packet`) goes through `abduco.c`'s `write_all`, whose retry loop treats
  `EAGAIN`/`EWOULDBLOCK` exactly like `EINTR` — `continue` with no wait. For a slow or
  non-draining client with a large backlog to replay, that spins the daemon's CPU instead of
  blocking. The server already runs a `select()` loop with a `writefds` set sitting unused for
  this purpose; the fix is to drive replay through it (queue the remaining chunks, mark the
  client's fd in `writefds`, resume the write when `select` reports it writable) rather than
  through a tight retry. Unreachable today because replay payloads in practice fit well within
  socket buffer sizes before a client can be slow enough to matter — worth fixing before Phase
  3's user-facing scrollback-budget preference lets that payload grow large enough to matter.
- **Nested-binary code-signing is unvalidated.** `SessionDaemon.resolvedBinaryPath()` symlinks
  to the bundled `fd-abduco` and Flight Deck `exec`s it directly; nothing here checks that the
  binary's signature matches expectations before that first `exec` under the app's hardened
  runtime. A binary that failed to sign (or was tampered with post-build) would only surface as
  a launch failure at exec time, not as a clear signing error. Worth a `SecStaticCodeCheckValidity`
  probe (or equivalent) the first time a launch resolves the symlink, logged clearly rather than
  left to whatever `posix_spawn`/exec reports.
- **Opportunistic `FdOutlog` hardening**, all in `vendor/fd-abduco/fd_outlog.c` /
  `server.c`, none exercised by any budget-trim or replay test because none of them are reachable
  short of an actual allocation failure or code that never runs on the path taken:
  - `fd_outlog.c`'s `ensure()` does not NULL-check `realloc`'s return before assigning it to
    `o->data` — an allocation failure on a very long-lived session (budget growth, not the
    normal trim-at-`2×budget` path) would silently corrupt `o->data` and drop the old pointer,
    leaking it. Belongs beside the existing bounded-budget design, not as a behavior change to it.
  - `server.c` never calls `fd_outlog_free(&server.outlog)`, so the log's buffer is never
    reclaimed. Harmless as written — the server only ever exits via `_exit`/signal, which the OS
    reclaims for free — but worth adding for symmetry with `fd_outlog_init`, and in case a future
    change adds a graceful-shutdown path that returns from `main`.
  - `server.c`'s `MSG_RESIZE` handler has a redundant self-assign: the `else` branch of
    `if (c->state != STATE_ATTACHED) { c->state = STATE_ATTACHED; ... } else { c->state = STATE_ATTACHED; }`
    reassigns a value the `else` condition already guarantees. Cosmetic; safe to delete the
    `else` body's assignment when next touching that function.
- **Debug and Release no longer share state — but only by file path, not by identity.** The
  daemon root (`/tmp/flight-deck-debug-<uid>`) and, since 2026-09-29, the state directory
  (`Flight Deck (Debug)`, with an override naming the live directory refused) are both salted
  by build. The latter closed the worst collision: a Debug bundle launched from a worktree's
  DerivedData restored the live `sessions.json`, resumed a duplicate agent for all 62 sessions,
  and the duplicates' newer `~/.claude/sessions/<pid>.json` rows won the registry tie-break —
  every question raised afterwards read as `idle` and never reached the phone. Still shared:
  the `UserDefaults` domain (one bundle id — preferences, pairing, `installID`) and the logs.
  The bundle-id half is planned in
  `docs/superpowers/plans/2026-09-24-debug-build-identity-isolation.md` (its Task 4 is the
  state-directory salt, now done). A **Release** bundle launched from DerivedData still reads
  the live deck; nothing but AGENTS.md rule 2 stops that.

## API-error badge (2026-09-03)

- **No backfill of API errors missed while closed.** `TailReader` starts a first look at an
  existing transcript at its current end, so a session that died while Flight Deck was not
  running gets no badge beyond whatever the `sessions.json` snapshot restored. Scanning
  backwards for a trailing error record means finding the last assistant record and proving
  nothing followed it — real complexity, deferred.

- **The API-error badge is claude-only.** `WireSession.apiError` is agent-agnostic, but only
  `ClaudeSession.events(inObject:)` ever raises it. Codex's failure shape needs its own probe
  against a current `codex app-server`; a claim about an older version is not evidence.

- **No notification when a session dies on an API error.** Deliberately deferred. A capacity
  blip kills many sessions at once, so this edge needs its own suppression design in
  `SessionNotificationPolicy` rather than riding the existing idle/waiting rules.

- **No project-header rollup for the API-error badge.** `SessionActivity.summaryRank` ranks
  activities and this is not one, so a collapsed project whose child died still shows that
  child's activity.

- **`FleetEventTag.apiErrorChanged` is not backward-degradable for an older phone.** The
  `WireSession.apiError` FIELD degrades cleanly — `decodeIfPresent` on an absent key is "no
  badge", not an error, and that half is real and tested. The new `FleetEvent` case is a
  different thing: `FleetEventTag`'s decoder is a raw-value `Codable` enum, so a phone built
  before this feature throws decoding a tag it does not recognise, and that throw propagates
  out of `FleetEvent.init(from:)` and `ServerFrame.init(from:)`. `FleetClient`'s `onUndecodable`
  salvage only rescues frames with `t == "ask"`, so the socket is torn down; the phone
  reconnects at the same `lastSeq`, `FleetReplicator.resume(from:)` replays the same event off
  the ring, and it throws again — a reconnect flap that only stops once the event ages past the
  ring floor and a resnapshot takes over. `planGateChanged` and `promptExpired` shipped with the
  identical exposure, so this is a third instance of a pre-existing repo-wide gap rather than
  something this feature introduced, and it only bites when the phone build is older than the
  Mac's — the ordinary direction of skew during a staged rollout, not the common case day to
  day.

## Hook-fed composer state (2026-09-19)

- **RESOLVED 2026-11-01: `events.ndjson` grew without bound and kept every payload.** It had
  reached 3.5 GB, holding every prompt and every tool's input and output in plain text. Both
  halves are fixed. **Trimmed at the writer:** `record.sh` pipes each payload to
  `flightdeck hook-record`, which writes only `session_id`, `hook_event_name`, `agent_id`,
  `tool_use_id`, `tool_name` and a SHA-256 `tool_input_digest` (`HookEventLine`), to an
  owner-only file. The digest is what `DialogAttribution` compares; legacy raw lines digest the
  same way. The system perl was rejected as the parser: 381 ms on a 2 MB payload, in a hook
  the agent waits on. **Rotated by the reader:** nothing reads a line twice, so once a drain
  has caught up past 1 MiB, `HookEventWatcher` renames the file aside, finishes it on the next
  drain, and deletes it. Ruling E's second-instance concern is met by tracking the inode: a
  different file at the path is read from byte 0, not skipped as a shrink. Main-actor decoding
  per tick is now of ~200-byte lines.

- **A never-anchored claude tab sits at `.unknown` until its next turn, not "one beat".**
  `applyRegistry` demotes readiness whenever no status-registry row names a tab's conversation,
  and it clears the watcher's fold for that session — but not the tail offset, so the tab is
  re-reported only when the agent emits its *next* hook event. For a freshly booted, genuinely
  idle claude that is its first prompt. Accepted: the level trigger's protection against a
  stale `.live` is worth strictly more than the boot window it costs.

  **What is NOT safe about it, stated plainly, because an earlier version of this entry said
  the opposite.** "The tab falls back to the legacy screen grammar" is a fallback, not a
  protection. `hasComposerBox` accepts the composer a dead claude leaves on screen (pty probe,
  2026-09-21), so `.unknown` refuses nothing that matters. A death is caught by demoting to
  `.absent` instead — but that needs an anchor to probe, so any tab that reaches a corpse
  without one is still decided by the screen, and typing a rename there runs it as a shell
  command.

  **The reachable path is a Flight Deck restart, not an exotic claude.** An earlier draft of
  this entry argued the residual away as "an agent that drew its input box and yet never wrote
  the file it writes at startup" — implausible, and beside the point, because the tab does not
  have to be the one that lost the race. `composerReadinessByTab` and `anchors` are both
  in-memory only, and detach persistence (`SessionDaemon`; see `SessionStore.reapAll`'s note on
  never terminating the daemon) is built precisely so a session survives an app quit and the
  next launch reattaches to it. So: claude dies at some point, Flight Deck is quit and
  relaunched, and the reattached tab comes up with no anchor, no readiness and a corpse on
  screen. No registry row will ever name it, no hook event is coming, and it reads `.unknown`
  for the life of the process. The agent *did* write its status file; Flight Deck forgot it
  across the restart.

  **Not a regression, and deliberately not fixed in that round.** The behaviour is identical to
  what shipped before the `.absent` work, and the same-run repro that was filed (quit with
  Ctrl-D, rename from the sidebar) really is fixed. The fix for this one is the second liveness
  source already proposed below: a live `claude` under the tab's own surface
  (`processRegistry.process(for:)` + `processInspector.descendants(of:)`) answers "is anything
  alive here" without an anchor, without a hook feed and without anything surviving a relaunch,
  which is exactly what this path lacks. A wider `.absent` cannot reach it — there is no
  evidence in the store to widen.

- **Multi-account amplification of that same reset.** While only one account has scanned,
  tabs belonging to an account whose watcher has not yet run resolve `anchor == nil` and reset
  on each such tick. Bounded by the second account's first scan, and in the safe direction.

- **Live in-app verification is a hand-off checklist, not a test** (ledger Ruling L). The
  end-to-end path — phone prompt idle and mid-turn, open a permission prompt and **deny** it,
  then inject; sidebar rename — needs a GUI session and a paired phone. The deny-then-inject
  case is the one that must not be skipped: it is the deadlock the design was reworked around,
  and the only thing standing behind it is the dialog veto's fail-open contract.

- **`closeSession`'s route through `resetComposerReadiness` is untested**, and two tabs sharing
  a `pinnedConversationID` make closing one `forget` the conversation the survivor still holds.
  The cost is one redundant re-emission of an already-correct value.

- **The codex exemption from liveness demotion rests on a measured-but-unpinned teardown
  behaviour, not a fixture.** `injectableReadiness` and `applyRegistry` (`SessionStore.swift`)
  both now justify skipping the demotion with a real finding: a `codex` quit under a pty
  (Ctrl-C/Ctrl-D, codex-cli 0.155.1, 2026-09-21) REMOVES its `›` marker on exit, so
  `CodexTextChannel.composer(_:)` finds nothing and `submit`/`submitRename` refuse on their own
  opening guard — unlike claude, which leaves its `❯` box drawn and needed the P0 fix. That
  replaces an earlier, false justification ("a shell draws neither codex's `›` marker nor its
  footer") which was true of a shell and beside the point — the failure mode is a corpse, not a
  shell. No fixture captures a dead-codex screen (`Tests/FlightDeckTests/Fixtures/Codex/` has
  none), so `CodexTextChannel.composer(_:) == nil` on a dead codex is asserted nowhere; the
  existing codex bare-shell tests exercise a live-but-elsewhere screen, not this one. Capturing
  one (verbatim, with `.captured.provenance.json` provenance, per the convention
  `Tests/FlightDeckTests/Fixtures/Claude/dialogs.captured.provenance.json` documents) and
  asserting against it would close this; deferred as disproportionate to a docs-only follow-up
  pass. It is also, like the rest of this section, a property of the CLI's own teardown that
  could change under a future codex release with no signal here — see
  `docs/codex-behaviour-claims-expire` in memory for the general pattern.

- **The `.absent` strand: a plain `claude` typed into the shell after Ctrl-D never recovers.**
  Both recovery paths in `demoteComposerReadiness` key off the tab's `pinnedConversationID`: a
  resumed claude reuses that session id, so its `SessionStart` clears the mark, and a fresh
  registry row for that same conversation frees it too. A user who instead types plain `claude`
  (no `--resume`) gets a brand-new session id — no registry row ever matches the tab's pinned
  conversation again, no hook event routes to it, and the tab stays `.absent` for the life of
  that process. Blast radius is small: `composerReadiness(for:)` has exactly one consumer, so
  only a `/rename` typed *into the conversation* is lost — the sidebar title still updates and
  persists (it does not go through the gate). Cheap mitigation, not implemented: a tab whose
  surface has a live claude descendant is provably not the dead one `.absent` was written for —
  `processRegistry.process(for:)` + `processInspector.descendants(of:)` already answer exactly
  that question two screens away, in `pinResolutions` — so "a live claude process under this
  tab's surface" could free `.absent` on its own, independent of `pinnedConversationID`, closing
  both this residual and the never-anchored one above in one mechanism.

- **The status file is a single point of failure for this whole safety gate.**
  `~/.claude/sessions/<pid>.json` (`ClaudeStatusFile.swift:3-9`) is Claude Code's own
  undocumented, unversioned file — nothing in this design owns its format or its continued
  existence. If a future claude release stops writing it, `SessionStatusWatcher` never anchors
  any tab, every demotion in `demoteComposerReadiness` lands in the weak `.unknown` branch (no
  `priorAnchor` to prove dead), and this P0 returns in full — a dead claude's composer stays on
  screen and `hasComposerBox` accepts it — while the hook feed keeps reporting `.live` right up
  to the moment of death, same as before this fix. This is the strongest argument for the
  `.absent` strand's mitigation above: a surface-process check does not depend on Claude Code
  choosing to keep writing a file Flight Deck has no contract for.

- **`./scripts/test-unit.sh` fails before running a single test when launched from inside a
  Flight Deck that was itself started by a UI-test runner.** The app inherits the runner's
  `XCTestSessionIdentifier` / `XCTestBundleInjectPath` / related env vars and passes them down
  the pty; `xctest` sees `XCTestSessionIdentifier`, tries to attach to an IDE session that died
  long ago, and exits with "Failed to establish connection to the IDE: Timed out while
  preparing IDE session." — after the build has already succeeded, so it reads like a harness
  crash rather than a polluted environment. Reproduces in the foreground; backgrounding is not
  the cause. Workaround: strip the vars before invoking `xctest`
  (`env -u XCTestSessionIdentifier -u XCTestConfigurationFilePath -u XCTestBundlePath -u
  XCTestBundleInjectPath -u XCODE_TEST_PLAN_NAME -u XCODE_SCHEME_NAME -u
  __XPC_DYLD_FRAMEWORK_PATH`). Folding that into `scripts/test-unit.sh` itself is a separate,
  deliberate change — not done here.
## From multi-agent ⌘K search (2026-09-21)

Full design: [superpowers/specs/2026-09-21-multi-agent-search-design.md](superpowers/specs/2026-09-21-multi-agent-search-design.md).
Plan: [superpowers/plans/2026-09-21-multi-agent-search.md](superpowers/plans/2026-09-21-multi-agent-search.md).

- **Flight Deck pollutes codex's own naming source, and `CodexSearchCorpus` has to work around
  it rather than fix it.** Every tab Flight Deck creates pushes its default title —
  `session N` — to codex via `thread/name/set`, so `session_index.jsonl` ends up full of
  names this app wrote, not the user. That is why codex naming needs a placeholder rule at
  all (`^session \d+$`, preferring a real first user message over it): without it, claude's
  "a rename always beats the first user message" rule would port straight across and ⌘K rows
  would read `session 206` for a conversation that actually opens on something else entirely.
  Fixing it at the source — not pushing a placeholder title to codex in the first place —
  would let claude's simpler rule port cleanly, but it is a change to `SessionStore`'s rename
  path, not to search, and the roughly 30 placeholders already written to existing users'
  `session_index.jsonl` files would still need the fallback regardless. Left as a rename-path
  fix for its own branch.

- **`~/.codex/archived_sessions/` is deliberately not searched.** `thread/archive` moves a
  rollout there as part of releasing it (`CodexAdapter` documents the RPC), so resurrecting an
  archived thread in ⌘K results would undo an explicit put-away rather than surface something
  merely old. If this ever needs revisiting, it is a product decision (should an archived
  thread be findable at all?), not a bug.

- **No per-agent ⌘K filter (`agent:codex …`).** YAGNI until a mixed result list is actually
  confusing in practice — codex is one additional agent today, and the `.automated` ranking
  tier already keeps its noisiest source (`codex exec`) out of the way. Add the filter syntax
  only once a real session shows it is needed, not ahead of that.

- **`PhoneSearchCandidates.build` never passes the real `agent` for a `.session` candidate**,
  so every open tab the phone contributes to name matching reads as `.claude` regardless of
  which agent it actually runs — unlike the desk's `SearchCandidates.build`, which does carry
  the real value. Inert today: `search.open` sends only a conversation id and a project path
  over the wire, so nothing on either end reads a `.session` candidate's `agent` field. Still
  a wrong value sitting in a field, and worth fixing before anything ever does read it.

- **`CodexRuntime.attach`'s live-ingest `TranscriptRef` carries the built-in codex home
  (`AgentID.codex.builtInHome`) as `accountHome`, not the tab's actual account**, even though
  discovery is per-account. Inert because `SearchIndex.ingest` never reads `accountHome` off
  a ref — it exists for codex naming during the backfill walk, which live ingest does not do
  — and the same shortcut mirrors what `ClaudeRuntime.attach` already does. Worth widening
  only if `accountHome` ever grows a second live-ingest reader.

- **The agent glyph draws only on a `.conversation` row, never on `.session` or `.project`,
  and that scope is load-bearing rather than incidental.** A `.session` row is a tab already
  open in the sidebar (or the phone's fleet list) and identifiable there the way it always
  has been, so a glyph would be redundant on the desk — but on the phone it would also
  currently be **wrong**: the `PhoneSearchCandidates` gap above means every `.session`
  candidate's `agent` reads `.claude` regardless of truth, so drawing a glyph from it would
  assert a false identity instead of adding a redundant true one. A `.project` row's `agent`
  is an unused placeholder value (see `SearchCandidates.build`), never a real one worth
  drawing either. Widening the glyph's scope needs the `PhoneSearchCandidates` fix first, or
  it ships a glyph that lies on exactly the platform it was added for.

## API-error auto-retry (2026-09-22)

Spec: [superpowers/specs/2026-09-21-api-error-auto-retry-design.md](superpowers/specs/2026-09-21-api-error-auto-retry-design.md).
An opt-in loop (**Retry after API errors**, off by default, in Shell & Environment →
Recovery; always on for a swarm agent that holds a task, rate limits excepted) that nudges an agent whose turn died on a transient API failure back to life on a
backoff ladder, riding the existing `pendingPrompts` queue rather than a second typing path.

- **The Mac shows the attempt number but no live countdown; the phone counts down.**
  `SessionAPIError.label` renders `"… · retrying, attempt 2"` and stops there. The sidebar
  row is a flat `HStack` with no subtitle slot, and `SessionSidebar.swift`'s
  `PhonePresenceBadge` doc comment already states the reason no row here gets a
  `TimelineView`: it would re-render the whole row on a display-linked schedule for state
  that is usually absent. A tooltip is also expected to be the wrong vehicle regardless: the
  standard `NSToolTip`/`.help(_:)` mechanism is not documented to re-read its string while the
  pointer just sits there, so a per-second countdown would likely need to be dismissed and
  re-shown to update — worse than a static attempt number. Not verified against AppKit source
  or measured on this build; recorded as expected platform behavior, not a confirmed fact.
  Deliberate non-fix regardless, since the flat `HStack` and the `TimelineView` rejection above
  hold on their own; the
  phone's banner (`SessionTimelineScreen`) is the one place this actually counts down,
  because it can afford a `TimelineView` scoped to a banner that is usually absent.

- **`SessionAPIError.kind` is now matched against an allowlist for policy, while still being
  rendered verbatim for display.** `AgentErrorVocabulary.kinds` (IntakeKit; since Track P it
  merges what were `CodexTurnRecovery.transientKinds` — `rate_limit_exceeded`,
  `server_overloaded`, `internal_server_error`, `response_too_many_failed_attempts`,
  `response_stream_connection_failed`, `response_stream_disconnected`,
  `http_connection_failed` — with claude's `overloaded`/`server_error` and
  `RateLimitClassifier`'s quota kinds) is the one place that vocabulary is judged; `kind` itself stays
  free text everywhere else, per the field's own "never matched against an enum" rule for
  *display*. The consequence: codex's error vocabulary is not ours and will grow, so a
  codex-cli upgrade can add a new transient kind the allowlist does not know about, and the
  loop will silently not retry it — fail-closed is the deliberate trade (a denylist would
  fail open onto a terminal error being retried forever instead). The allowlist was derived
  by driving a real codex TUI against a local upstream returning 429 (codex-cli 0.155.1,
  2026-09-21); only `response_too_many_failed_attempts` was captured verbatim that way (the
  fixture is `Tests/FlightDeckTests/CodexRolloutMapperTests.swift`), and the rest were
  converted from the app-server's camelCase schema to the rollout's snake_case by rule, not
  observed. Re-probing the same way — a real `codex` TUI against an upstream that returns
  each status the allowlist claims to cover, reading the resulting `task_complete.error`
  record straight off the rollout `.jsonl` — is how this gets checked after an upgrade; the
  probe rig itself was scratchpad-only and was never added to the repo, so there is no script
  to just re-run.

- **Task 5 fixed a pre-existing starvation that was never filed as a bug.** `applyRegistry`
  is driven only by `SessionStatusWatcher`, which exists only for agents answering
  `hasStatusRegistry` — true for claude, false for codex (`SessionStore.startStatusWatching`,
  `startWatching(tabID:)`). So on a codex-only fleet, `flushPendingPrompts` (phone-sent
  prompts and the auto-resume nudge) and `flushPendingRenames` never flushed at all — nothing
  drove them. This auto-retry feature would have reproduced the identical gap for its own
  nudge on day one had it been built on the same tick, so the fix landed underneath it
  instead: the registry-tick `defer` body was pulled into `maintenanceTick()`
  (`flushPendingRenames`, `flushPendingPrompts`, `flushPromptQueue`, plus the new
  `flushRetryBackoff`), called both from `applyRegistry`'s `defer` (unchanged for claude) and
  from a new registration on the shared `WatchClock`, which ticks every agent regardless of
  status registry. All four flushes are idempotent and deadline-guarded and `inject` is
  re-entrancy-guarded, so the two call sites landing in the same instant is safe.

- **A per-tab "stop retrying" cannot work by clearing `retryAttempt`, and now does not.**
  `flushRetryBackoff`'s "not armed, preference on" branch re-judges any tab whose
  `retryAttempt` is `nil` on every tick it sees one, and re-arms it at `resumedRung` if the
  failure is still transient — so clearing the field is undone on the very next tick, and at
  rung 1 if the episode went too, which makes the typing arrive *sooner*. The suppression
  signal this entry predicted would be needed is `SessionStore.retryInterrupted`, added for
  the interrupt stop below; a future user-facing cancel control should set that rather than
  clear state.

- **Pressing Esc stops the loop on codex, and needs no equivalent on claude.** `turn_aborted`
  now also maps to `AgentEvent.turnAborted`, which strips the tab's schedule, forgets its
  `RetryEpisode` and latches `retryInterrupted` so the re-arm branch above cannot undo it —
  while leaving the error badge standing, because the last turn really did fail. Claude has no
  abort signal to map and needs none: every `"type":"user"` transcript record emits
  `.progressed` (`ClaudeSession.events(inObject:)`), and `.progressed` clears `apiError`
  outright, schedule included — so a claude interrupt stops the loop by clearing it. The latch
  is lifted by a turn that completes with no error, which is the only evidence the outage is
  actually over, and dropped with the tab in `closeSession`. A re-report of the same failure
  does **not** lift it: the user stopped this loop by hand and a repeat of the error they
  stopped it over is not new information. Nor does toggling the preference off and back on:
  nothing in that path touches `retryInterrupted`, so a tab the user interrupted by hand stays
  latched across the cycle and does not resume — a per-tab interrupt outranking the global
  toggle, which is the right precedence, just not the symmetric one the re-arm branch's own
  comment used to claim.

- **The rung advances at queue time, not send time.** `flushRetryBackoff` calls
  `armed(_, attempt: attempt + 1)` in the same pass that queues the `DeferredPrompt` — before
  `flushPendingPrompts` has actually typed anything. So a nudge that `cancelSupersededPrompts`
  drops (the session went busy on its own) or that misses the 120s `resumePromptWindow`
  deadline (`SessionStore.resumePromptWindow`) still spends a rung, even though nothing was
  typed. This is pre-existing shape from the scheduler's first cut, narrowed since by the
  "one nudge in flight per tab" and "already working" guards in the same function; recorded
  rather than fixed, since a rung spent on a no-op nudge just makes the next real one wait
  proportionally longer, never shorter.

- **Two pre-existing test faults were observed while building this feature, in code it never
  touches, and neither was chased — the "isolate, don't loop" rule.** A malloc abort in
  `QuitReapTests`, seen twice across separate runs during this work — a memory fault, not an
  assertion, so it will not present as an ordinary flaky test — and Fleet/Pairing networking
  flakiness (sockets/TLS/async timeouts), seen in 2 of 4 runs across one task. Task 9's own
  two-suite gate run was clean on both suites, first try, with neither fault recurring — see
  the commit that lands alongside this entry for the tail output.

Two smaller things worth recording alongside the above, found reading `CodexEventMapper`
rather than by design:

- An `error` present on a `task_complete` record with `codex_error_info` absent or `{}`
  yields a **kind-less** `SessionAPIError` (`kind: nil`, `isTransient: false`) rather than
  `nil` — the badge still raises, just with no kind to show or retry on. Defensible default
  (a failure with no parseable info is still a failure worth surfacing), currently untested.
- `CodexEventMapper.apiError(fromTurnError:)` reads the single key of a `codex_error_info`
  object with `object.keys.first`. `Dictionary.Keys` has no defined ordering in Swift, so a
  malformed multi-key payload — not in the published schema today, but nothing parses it away
  — would pick a `kind` non-deterministically rather than failing loudly.

## Flight Control setup/enable (2026-09-22) — a known-corrupted repo from before `66fa004`

- **A repo that ran "Enable/Set Up Flight Control" during the window when `FlywheelSetup` appended
  shell lines to `.git/hooks/pre-commit` has a permanently broken `pre-commit` — deliberately
  not auto-repaired.** Before `66fa004`, `installBeadsSyncHook` appended `br sync
  --flush-only` / `git add -A .beads` directly to `pre-commit`, which `am guard install`
  writes as a Python chain-runner (`#!/usr/bin/env python3 ... sys.exit(first_failure)`) —
  appending shell to it is a `SyntaxError` that fails every commit in that repo. `66fa004`
  fixed the *install* path (beads-sync now lives as its own `hooks.d/pre-commit/` script and
  never touches `pre-commit`), but neither it nor anything since detects or repairs a
  `pre-commit` a pre-fix run already corrupted: re-running Enable installs the hooks.d script
  correctly but leaves the bad append in `pre-commit` in place, since nothing in
  `FlywheelSetup`/`FlywheelProjectProbe` reads that file's *contents* looking for the old
  shell lines — only for the guard markers. Known scope: essentially just `~/fw-functest`
  (already hand-repaired), since the buggy code path never shipped anywhere off this branch.
  Manual fix, if another one turns up: remove the appended `br sync --flush-only` / `git add
  -A .beads` lines from the end of `.git/hooks/pre-commit`, leaving the Python chain-runner
  otherwise intact. Document, don't auto-heal, unless this recurs somewhere it can't be
  hand-fixed once.

## From the rename-injection fix wave (2026-09-22)

Whole-branch review of the two fixes that landed `f0399b6` (release the injection mark on
every path, not only when text was sent) and `46c2402` (admit the two-row composer claude
draws right after a submit). No Critical or Important findings; these are the Minor residue,
recorded rather than fixed in this pass.

- **`killedADraft` is a guaranteed false positive on the screen `46c2402` newly admits, and
  the compensating `sendYank()` can paste stale kill-ring content into the user's composer.**
  On `busy-echo-only` the `❯` row holds the echo of the just-submitted prompt, not a draft —
  the input buffer is empty. Proof from the corpus: when a real draft coexists with the echo,
  the capture is `busy-draft-below-echo`, which `InputBar.read` returns as TWO rows, so
  `submit`'s `bar.rows.count == 1` guard refuses it — so at `rows.count == 1` on an echo
  screen, `before` is provably not a draft. Ctrl+U therefore kills nothing, but ~120ms later
  claude has usually scrolled the echo into the transcript, so `after` = "" ≠ `before` →
  `killedADraft = true` → `sendYank()` fires at `ClaudeTextChannel.swift:212` after the
  Return, replaying the PREVIOUS kill — typically the user's own already-submitted draft,
  which reappears in the box.

  Not urgent: the yank is after `sendReturn()`, so it can never submit anything; the rename
  lands correctly; the text is one undo away. And it is NOT a regression from this branch —
  post-`worktree-hook-composer-state` the `.live` arm never consults `hasComposerBox`, so
  echo screens were already admitted there; `46c2402` only extends the exposure to the
  `.unknown` arm.

- **Claude's rename leg retires its pending entry without the identity re-check codex's leg
  has.** `SessionStore.swift:5768`'s `onSent: { self?.pendingRenames[id] = nil }` is
  unguarded, whereas `injectRename`'s `onFinished` (`SessionStore.swift:5800`) guards
  `pendingRenames[id] == name`. Safe today: `ClaudeTextChannel.submit` checks `stillWanted()`
  and calls `onFinished(true)` in the same synchronous MainActor block
  (`ClaudeTextChannel.swift:205-213`), so nothing can replace the entry in between. But the
  protocol `f0399b6` wrote now explicitly permits multi-hop settles, and
  `CodexTextChannel.submit` demonstrates the gap — it checks `stillWanted()` at
  `CodexTextChannel.swift:179` and calls `onFinished(true)` at `CodexTextChannel.swift:195`
  across a real 120ms hop. If claude's channel ever grows a second hop, the unguarded clear
  silently drops a replacement rename. One-line hardening when someone touches that path.

- **`CodexTextChannel.submitRename`'s cancellation path still loses the user's draft, and the
  justification in `restoreDraft`'s doc comment (`CodexTextChannel.swift:235-266`) is weaker
  than it reads.** That exit is at the SAME point in the drive as `submit`'s superseded exit
  that `f0399b6` just fixed: the kill has gone out and the post-kill screen is still readable.
  `restoreDraft`'s doc argues that by the time "either exit path calls it" the screen has
  moved through `/rename` — true of the two exits that DO call `restoreDraft`, false of this
  one, which simply never reads. So the fix is three lines (read
  `composer(injector)?.content`, same confirmed-change condition as
  `CodexTextChannel.swift:178`), not the structural impossibility the paragraph implies.

  Parity note worth recording: for the same user-facing gesture — a sidebar rename preserving
  an in-progress draft — claude restores and codex does not, because they travel different
  channels. AGENTS.md's "a feature shipped for one adapter is a defect" rule applies, but the
  window is two renames in flight inside ~600ms, and it predates this branch.

## From Flight Control Observe Level 1 (2026-09-25)

- **There is no UI path to disable Flight Control once enabled.** `ProjectSettings.flywheelEnabled`
  is only ever set `true` — `ProjectHeaderRow.swift:161`'s enabled-state menu item is
  `Button("Flight Control coordination enabled") {}.disabled(true)`, a genuinely inert label, not a
  toggle. `FlywheelObserveService.disable(project:)` (`FlywheelObserveService.swift:72-77`)
  is fully implemented and unit-tested but has zero call sites in `Sources/`. No runtime
  defect follows from this — a project can only ever be enabled, and enabled works — but it
  means `docs/FLYWHEEL-OBSERVE-CHECKLIST.md` step 8 (disable → drawer gone, no watcher) is
  not yet testable. Surfacing a real disable control is the follow-up.
- **`SessionStore.jumpToObserveRootCause()` is a live no-op today.** Its root-cause
  computation is correct and exercises the same `DependencyGraphLayout` the DAG overlay
  draws from (`SessionStore.swift:2395-2414`), but `FlywheelWatcher.repollNow()` hardcodes
  `depEdges: nil` in every `FlywheelSnapshot` it produces (`FlywheelWatcher.swift:145-149`,
  see the transport/lane note above), so `DependencyGraphLayout.layout`'s `rootCauseID`
  has no edges to reason over and is `nil` for every projection assembled from real reads —
  `jumpToObserveRootCause()` guards on exactly that and returns without moving selection.
  The wiring (drawer button → store method → layout → jump) is correct and covered by unit
  tests against hand-built projections; only the live `depEdges` data source is absent. See
  `task-12-fix-1-report.md`.
- **`ObserveDrawer` never threads `FlywheelProjection.lanesUnavailable` through to
  `ObserveLaneModel`.** `FlywheelProjection.project(...)` does compute a real
  `lanesUnavailable` set from which snapshot lanes came back nil
  (`FlywheelProjection.swift:54-74`), and `ObserveLaneModel.row(...)` does know how to render
  a degraded lane as the literal text "unavailable" (`ObserveDrawer.swift:59-65`) — but
  `ObserveDrawer.expanded(_:)` calls `ObserveLaneModel.lanes(for: agent, unavailable: [])`
  with a hardcoded empty set (`ObserveDrawer.swift:150`), so that path is exercised only at
  the unit-test level (`ObserveLaneModelTests`), never through the live view. Concretely:
  because `reservations`/`depEdges`/`events` are also permanent nil-stubs at the read-command
  layer (next item), Files/Dependency/Activity always render their own "nothing here" copy
  ("no held or waited-on files", "no blocking dependency", "no recent activity") rather than
  "unavailable" — cosmetically different from what the design intended, not a data-loss bug.
  Flagged for this exact follow-up in `.superpowers/sdd/2026-09-24-flywheel-observe/
  progress.md`'s Task 10 ruling; one-line fix (pass `projection.lanesUnavailable` through)
  once there's a projection worth degrading against.
- **`FlywheelReadCommands.reservations`/`.depEdges`/`.events` are permanent nil-stubs**, not
  conditional on `am`/`br` being installed or reachable — they never attempt a subprocess
  call at all (`FlywheelReadCommands.swift:79-102`). Task 1's live probe confirmed each
  command's argv and envelope shape but never captured a positive-path row (an empty
  `all_active`, a `dep list` that needs a real issue id, an empty `events` array), so the
  per-row/per-event Decodable shapes are unconfirmed and were deliberately left un-guessed
  rather than risk silently decoding nothing — or garbage — forever. `FlywheelWatcher`
  therefore only ever shells out to `am agents list` and `br list --status in_progress`
  ("two shell-outs, not five," `FlywheelWatcher.swift:126-130`). This is the root cause of
  both nil-stub items above and is the one lane-availability fact
  `docs/FLYWHEEL-OBSERVE-CHECKLIST.md` step 2 calls out directly.
- **All three `FlywheelNotifier` triggers (persistent block, stalled-holder collision,
  dependency cycle) are inert against live data in Level 1.** Each is fully wired and
  unit-tested against hand-built projections (`FlywheelNotifierTests`), but nothing live can
  satisfy any of them today. The block trigger (`evaluateBlocks`, `FlywheelNotifier.swift:70-
  84`) fires on `agent.status == .blocked`, which `FlywheelProjection.project(...)` derives
  solely from `bead.status == "blocked"` (`FlywheelProjection.swift:109`) — but the only live
  bead read is `br list --status in_progress` (`FlywheelWatcher.swift:126-130`), which by
  definition never returns a blocked bead, so no live projection can ever carry a `.blocked`
  agent. The stalled-holder collision trigger (`evaluateCollisions`) needs the
  `reservations` lane, and the dependency-cycle trigger (`evaluateDependencyCycle`) needs the
  `depEdges` lane — both permanent nil-stubs per the item above. `br blocked` was confirmed
  available during the Task 1 probe
  (`docs/superpowers/notes/2026-09-24-observe-command-shapes.md`, fixture
  `Tests/FlightDeckTests/Flywheel/Observe/Fixtures/br-blocked.json`) but is deliberately not
  wired: its `BlockedIssue` schema carries `blocked_by[]` but no `assignee`, so lighting up
  the block lane is a design task (a join to figure out which agent a blocked bead belongs
  to), not a one-liner — that fixture currently has no consumer. All three triggers are
  ready to light up, unit-test-verified, the moment a future level wires the lanes/join they
  need.
- **`DependencyGraphLayout`'s longest-path ranking can over-rank a node reachable only
  through an out-of-set intermediate.** A chain A(in-set) → X(not in the polled bead/edge
  set) → C(in-set) still contributes `rank[X] = rank[A] + 1` during relaxation even though X
  is never placed as a node, which can push C's rank deeper than a same-length in-set-only
  path would. Parked during the Task 4 layout work as a real but narrow edge case (needs an
  edge into a bead outside the current poll's known set, which the live nil-stub `depEdges`
  makes unreachable today regardless) — noted here per
  `.superpowers/sdd/2026-09-24-flywheel-observe/progress.md`'s flag for this task.
- **`DAGCamera` has two unguarded degenerate-input cases**, both latent rather than currently
  reachable given the same `depEdges` nil-stub: `graphPoint(fromViewPoint:viewport:)` calls
  `.inverted()` on the view→graph transform with no `scale == 0` guard
  (`DAGCamera.swift:26-28`) — Core Graphics returns the original (non-inverted) transform
  rather than crashing on a singular matrix, so the failure mode is a silently wrong
  hit-test, not a crash; and `fitting(_:viewport:padding:)` divides `viewport` by `rect`'s
  width/height with no zero guard (`DAGCamera.swift:38-42`), so a bounds rect that is zero on
  both axes would produce an infinite-scale camera. In the current `DependencyDAGOverlay`,
  the minimap's bounds always include each node's non-zero `nodeSize`, so this doesn't fire
  from the shipped drawing path today — but `SessionStore.jumpToObserveRootCause()` builds a
  layout with `nodeSize: .zero, spacing: .zero` (geometry is irrelevant to that call's
  `rootCauseID`-only use), so any future code path that fed *that* layout's node positions
  into a `DAGCamera.fitting` call would hit it. Parked per
  `.superpowers/sdd/2026-09-24-flywheel-observe/progress.md`'s flag for this task, alongside
  the Task 4 rank-leakage item above.
## What actually sent CSI-u at a bare shell (2026-09-25)

**Supersedes the entry written here on 2026-09-24**, which asked whether Claude's composer acts
on `ESC[117;5u`. That entry has been withdrawn, not left in place — its own claim was wrong, so
it is not reproduced here; docs/HANDOFF-agent-surface-findings.md §4 keeps the record of what it
said and why. The question it asked is moot regardless: `TextInjecting.sendControl` does not send
that sequence.

`sendControl` passes an explicit control byte via `text:`, and **that byte is what reaches the
terminal, under the kitty keyboard protocol as well as the legacy encoding.** Traced link by link
through ghostty's encoder: Flight Deck never sets `unshiftedCodepoint` (it defaults to 0 and
nothing in `Sources/` assigns it), ghostty's kitty table holds no plain letters, and
`key_encode.zig:132` synthesizes a fallback entry only when `unshifted_codepoint > 0` — so no
entry is found and the `:217` fallback writes `event.utf8` verbatim. `KittySequence` is built
only *after* that point. Full derivation, and the correction of the earlier wrong claim, in
docs/HANDOFF-agent-surface-findings.md §4.

**The open question is now an observation nothing explains.** Live test #3 left the literal text
`;5u;5u/rename Rename 3` at a zsh prompt after claude was killed in that tab — two CSI-u tails,
matching Ctrl-E then Ctrl-U. The traced path cannot emit them, and `git log -S` shows `text: byte`
entered in 6c2a39d and never changed, so the code under test did carry it. Either some other path
sent those keys, or an assumption in the trace is wrong. **Unexplained.**

**Two things must not be inferred from this.**

- **The draft-rename bug has no identified cause.** A rename into a composer holding a draft
  submits the draft; the "Ctrl-U leaves as CSI-u so the box never clears" hypothesis is dead, and
  nothing has replaced it.
- The byte's survival is **an unguarded invariant, not a guarantee.** Any caller that supplies an
  unshifted codepoint — as the real `NSEvent` path derives for a human keypress — flips the same
  call to `ESC[117;5u` and discards the byte. Nothing in the suite can catch that: no test stands
  on a real surface.

**Binding on any probe that settles this.** It **must record which keyboard mode was active and
which code path actually sent the keys, and must refuse to report a verdict if it cannot
establish both.** This is not boilerplate. This project has now produced four wrong conclusions
from probes that asserted an outcome for a configuration they never established — including one
where a bare pty left claude in *legacy* mode, so the probe exercised an encoder ghostty never
uses in production, and including the 2026-09-24 correction above (**withdrawn**, not restored —
see docs/HANDOFF-agent-surface-findings.md §4, which keeps the record). A probe that cannot name
its configuration must fail, not conclude. See docs/HANDOFF-agent-surface-findings.md §7.

## Claude has no live coverage in the adapter suite (2026-09-25)

This branch's stated top priority was `claude.openPromptReader` — "the one row that should have
caught 2.1.281 and didn't" — so it was rewritten to drive a live `claude` instead of the frozen
`question-single.captured.jsonl` fixture (claude 2.1.241) it used to parse. The rewrite works,
but its verdict moved `ok` -> **`error`**: a sandboxed claude cannot authenticate. Claude Code
keys its keychain credential to a hash of `CLAUDE_CONFIG_DIR` — the default home uses the service
`Claude Code-credentials`, any other config dir uses `Claude Code-credentials-<hash>` — and
`AgentSandbox` hands every run a fresh temp home whose hash has no entry, so the sandboxed session
always comes up "Not logged in", regardless of what `.claude.json` was copied in. Unblocking it
means extracting the user's real OAuth token out of the login keychain — a security-sensitive act,
escalated rather than performed here.

`claude.escapeDeniesPermission`, the other row this branch added, needs the same thing (a real
approval dialog raised in a live, authenticated claude pty) and hits the identical guard. So
**claude has no live coverage in this suite today** — both of its live-turn rows fail closed on
sandbox auth rather than measuring anything — and a `--tier full` run against the committed
baseline exits `3` (harness failure) on that account.

Stated plainly rather than buried: the plan's own top priority is **not delivered.**
`claude.openPromptReader` still cannot catch a 2.1.281-class change; the honest gap it can close
is refusing to report a false `ok` the way the frozen fixture did. That is a real improvement over
a green fixture that measures nothing live, but it is not the fix, and exit code `6` (version
drift, see `scripts/adapterprobe/README.md`) is the compensating control that currently stands in
for it — a version bump gets caught, a same-version behaviour change on claude still would not.

Also unproven: **all three** new full-tier rows have never once run to completion against a live
agent. The two claude rows (`claude.openPromptReader`'s live rewrite,
`claude.escapeDeniesPermission`) stop at the auth guard above.
`codex.codexPasteDetectsSameBurstReturn` is not blocked by auth but has simply never been run —
`baseline.json` was last written before this branch and holds no cell for it, so no comment may
cite it as evidence yet. `baseline.json` is deliberately not refreshed against this branch; see
`scripts/adapterprobe/README.md`'s baseline note for the resulting diff.

**Two premises inside the codex paste row are untested, and both fail SAFE — to `error`, never to
a wrong verdict — which is also why its expected first live result is `error` rather than `ok`.**
(1) It establishes "typed" by looking for the marker in `term.display()`, which assumes codex
renders a detected paste literally rather than as a `[Pasted N chars]` placeholder; no codex
fixture captures a pasted composer, so this is unverified. (2) It reads the rollout path `prepare`
returned, which requires `codex resume <id>` to append to that same file — and this suite already
records `codex.resumeCommand` as **broken** (history not reattached). Whoever runs `--tier full`
first should expect to debug the row before trusting a verdict from it, and should read an `error`
here as "the row could not establish its configuration", which is what it is designed to say.

## adapterprobe: two harness gaps found while wiring the drift gate (2026-09-25)

Both found incidentally during the durable-control-surface work, both verified against the code
at `d85a40f`, and both are pre-existing rather than introduced by it.

**1. `seed_one_turn` never confirms a model turn completed, so no claude row has ever exercised
one.** `run.py:333-349` types a marker, waits for **its own echo** (`term.wait([seeded_marker])` —
which matches the instant the typed line is echoed, regardless of whether the model ever answers),
then dwells `pump(20)` and tears the pty down. Its docstring is candid that it does not depend on
the model replying. So a row that asks for "prior history to attach to" can proceed against a
transcript holding a user line and no assistant turn. This is the *deeper* reason the
`openPromptReader` row sat green through claude 2.1.281 — the frozen fixture was the visible half;
the other half is that the suite's claude arms never completed a live turn at all. Fixing it means
waiting on something only a real reply produces, which costs tokens, so it is a `--tier full`
concern and wants a positive control of its own (see the codex paste row for the shape).

**2. `ANTHROPIC_BASE_URL` leaks into the sandboxed agent.** `sandbox.py:24-29`'s
`_CLAUDE_SESSION_MARKERS` strips the `CLAUDE_CODE_*` family so a probe running *inside* a Claude
Code session does not inherit transcript-disabling state — a good guard — but it does not strip
`ANTHROPIC_BASE_URL`. That variable is set in this machine's environment
(`http://localhost:8787`), so a sandboxed `claude` points at a local inference gateway rather than
the real API, and every live claude row silently measures whatever that gateway does. Add it to the
strip list. Two consequences worth separating: it is a **sandbox-hygiene bug** regardless, and it
independently answers spike B7 in the control-surface plan, which recorded the proxy route as
"unresolved, needs execution" — the base URL *is* honoured and a gateway is already running, so a
proxy tier would be far cheaper than the plan assumed. That does not make the proxy a good idea
(it is observation, never control, and blind to everything client-side); it just removes the
feasibility unknown.

## From Flight Control intake, phases 1–3 (2026-09-26)

- **In-process triage and release are lost on quit.** `IntakeService` runs triage and release
  as an in-process `Task`, tracked only in its own `tasks: [UUID: Task<Void, Never>]`
  dictionary — if Flight Deck quits mid-turn, the `Task` is simply gone, and the intake is left
  `.interrupted` at the next launch for the human to Retry. Shaping rounds no longer have this
  problem: they run in the detached `flightdeck intake run <id>` runner (see ARCHITECTURE,
  "Planning rounds"), which survives an FD quit. Triage and release could move onto the same
  runner; nothing has needed it yet, since both are single short turns.
- **`br update` has no `--if-version` precondition.** Release re-reads and rechecks every
  bead an op touches (`DriftClassifier`) right before writing it, but there is still a window
  of real milliseconds between that recheck and the write where another actor could get in —
  FD has no way to make the write itself conditional on the state it just observed. Today's
  mitigation is the recheck itself: a mismatch stops the release right there, before that
  bead's write, and leaves the intake `.partiallyReleased` with the mismatch as its
  `ReleaseRecord.error` — it never applies over the change. An upstream `br update --if-version <n>` (or similar optimistic-lock
  primitive) would close the window instead of narrowing it; filed as a `br` feature request,
  not something FD can fix on its own side.
- **No graph review UI yet — DONE (task-graph-views, 2026-11-02).** The release sheet is gone:
  from review on the task views (Graph, Board, Outline) take over the detail pane over the
  change set laid on the triage graph, with drift, drops, edits and Release in place
  (ARCHITECTURE.md, "Task views and inline review"). Still not built: a project-wide Tasks tab
  over the whole graph, and navigating from a task to the intake that touched it.
- **A drifted op cannot be re-triaged — covered by Send Back (2026-11-02).** A drifted task's
  inspector offers Send Back…, with the note started from the drift ("Drifted: <reason>.
  Suggested: <rating>"), and a Revise round re-derives the chosen tasks against the triage graph.
  It is not a re-triage against the *live* graph; the original note follows.
  Confirm (release against the bead as it is now) and
  Drop are the only answers the review offers to drift. Sending just the drifted ops back to
  the triage agent against the live graph — so it can re-derive the edit rather than the human
  accepting or discarding it wholesale — is deferred; today the nearest thing is discarding the
  intake and capturing the intent again.
- **Finishing a partial release re-sends edits that landed.** `resumeRelease` keeps the tasks
  the first attempt made (`priorRelease.idMap`), but not which edge, edit or reopen steps landed:
  those run again. br treats each as a no-op, but the holder of an in-progress task whose edit
  landed the first time is told about it a second time. Recording the landed step indices in
  `ReleaseRecord` and passing them to `ApplyPlanner.plan(skipping:)` would end that.
- **Claude triage's `br` deny rules match the verb in first position only.** `HarnessCommand`
  passes `--permission-mode dontAsk` and denies every `br` write verb as `Bash(br <verb> *)`, which
  beats any allow rule a project's `.claude/settings.json` adds. A command that puts a global flag
  before the verb (`br --actor x create …`) would not match those patterns; it would still need
  an allow rule broad enough to cover it (`Bash(br:*)`). Codex triage is unaffected — its sandbox
  is `read-only` at the OS level. A tighter fix is a `br` wrapper on the triage `PATH` that refuses
  write verbs wherever they appear.
- **Retry discards the Q&A that got the intake there.** `IntakeService.retry(_:)` clears
  `exchanges` and re-runs triage from `.initial` on the unchanged intent text — deliberate
  (its own comment: "the earlier Q&A goes with it — the agent will ask again if it still
  matters"), since the old session's context is exactly what may have gone wrong, and a
  fresh triage against a re-read graph is the only safe base after an interrupted release.
  Noted here rather than as a bug because it is a real cost to the human when a triage failed
  *after* several rounds of clarifying answers: they answer the same questions again. A
  `retry` that replayed `exchanges` as follow-up turns before failing forward on the current
  question would recover that, at the cost of trusting stale context more than today's design
  wants to.

## From Flight Control intake, the round engine (2026-09-27)

**Next** — designed in the spec, deliberately not in the round-engine plan:

- **Branches and rewind.** The tape is a straight line: there is no ⏮, so a paused or failed
  round can only be retried (⏯/⏭/⏩ rerun the next round from the head), never re-targeted to
  an earlier checkpoint. Spec §6.4's branches — play forward from an earlier checkpoint, keep
  the old line, compare lineages — need a rewind command, a `parent` that can point anywhere
  (`Checkpoint.parent` already exists), and a strip that draws forks.
- **The Beads tab and graph review.** Still unbuilt (see the phase 1–3 entry above). The
  shaping view shows a change set as a list of ops; nothing yet lays it over the graph.
- **Oracle, grok and gemini slots.** `Harness` is `codex | claude` only. Spec §6.2's slot-kind
  interface (`start`/`adopt`/`result`/`cancel`), oracle's browser runner with its
  `challenge`/`tierUnavailable`/`uiChanged` diagnoses, and the unverified grok/gemini adapters
  are all next.
- **Coverage metrics balanced against fidelity — DESIGNED AND BUILT (2026-09-29).** Refine
  rounds can now cross-check (a second model family reviews the same round), and
  `CoverageSeries` folds both reviewers' verdicts into a band. Spec:
  [superpowers/specs/2026-09-29-flight-control-coverage-design.md](superpowers/specs/2026-09-29-flight-control-coverage-design.md).
  Plan: [superpowers/plans/2026-09-29-flight-control-coverage.md](superpowers/plans/2026-09-29-flight-control-coverage.md).
  Deferred out of this branch (each its own later spec, design §10):
  - **The shadow probe** for Gemini / Grok / Qwen (handoff §4): score-only integrate, a
    `probes/` directory beside `checkpoints/`. Reuses this design's clustering and
    `CoverageReading`.
  - **An OpenAI-compatible (or per-vendor) harness** (handoff §5).
  - **Cross-tape project index** ("Feature plans here usually saturate by Refine 2"), and
    calibrating `CoverageThresholds` / `CoverageTargets` from finished tapes.
  - **Reviewer family rotation per round and a reviewer persona.**
  - **Cost per accepted issue by family** (needs a codex price table, or tokens as the unit).
  - **Draft-stage metrics** (draft overlap, unique coverage, synthesis provenance).
  - **Change severity** (major/minor).

  **First real cross-check (2026-10-02) — the estimate is not usable yet.** One Refine round
  over a copy of the larkOS intake (`RoundsLiveProbeTests`, skipped by default; 1009 s; claude
  seats $2.92, codex 919k in / 15.8k out tokens): codex made 57 single-issue proposals, claude 12
  — one per plan section, each bundling numbered sub-issues (mean 3,345 chars vs codex's 511;
  its own summary said "75 problems"). So n1=49, n2=12, both=8 compares issues against sections,
  and Chapman (~71, MANY LEFT) is meaningless. The integrator's 8 clusters were section matches
  (3 good, 1 weak) and it missed obvious sub-issue duplicates; the text matcher found 0 in
  common and the disagreement note fired, correctly. **Next:** make the review prompt/schema
  force one issue per proposal (or have the integrator split bundles) before any threshold is
  calibrated. Also seen: codex's `run.json` `finished` lands ~105 s after its last event, at the
  same moment as the parallel claude seat — unexplained.

  Residuals noticed while building, deliberately not fixed on this branch:
  - Plain (non-cross-check) Refine rounds still ignore the reviewer's fallback (pre-existing
    `seat` behavior), while cross-check rounds honor it. It's inconsistent; a ruling kept it
    out of this branch.
  - A non-cancellation I/O error in the cross-reviewer's run setup pauses the round (it should
    degrade to `.failed` instead, the same way a cross-reviewer failure elsewhere does).
  - No test covers pausing while the cross-reviewer is still running — cancellation is proven
    only by reading `CommandRunner`'s killpg path, never exercised live.
  - `CoverageSeries` re-reads `changes.json`/`verdicts.json` that the convergence fold already
    read in the same task — two passes over the same checkpoint files.
  - Every `CoverageThresholds` / `CoverageTargets` value is an uncalibrated placeholder: one
    intake existed while this was built, and it stopped before Refine 1, so nothing has tuned
    the band boundaries or the per-fidelity stop targets against a real run.
  - **The GUI check is the maintainer's** (agents can't drive the GUI, AGENTS.md rule 2): turn cross-check
    on for an intake, continue Refine 1, confirm two reviewer rows run, then check the LCD's
    COVERAGE cell and the coverage card's counts against `checkpoints/<n>/crosscheck.json`.
- **Detection UI.** `IntakeService.availableModels()` only probes PATH for the two CLIs and
  fills in fixed defaults. Spec §6.2's detection — plan type and rate limits from
  `codex app-server`, `claude auth status`, per-value source labels, unreachable tiers shown as
  unavailable with a reason — is not built, so the Rounds editor's model field is free text.
- **The convergence gauge — FIXED by the planning UI redesign (2026-09-28).**
  `ConvergenceSeries` (IntakeKit) folds every Refine/Polish cycle into a verdict
  (`tooEarly`/`converging`/`plateau`/`diverging`), folded off-main by
  `IntakeService.refreshConvergence`, and the LCD's CONVERGENCE cell, the section heatmap and
  the churn lane draw it (`ConvergenceCellModel.swift`, `ConvergenceViews.swift`). Its
  thresholds are still untuned — see the planning-UI section below.

**Accepted residuals:**

- **Three app processes still use `waitUntilExit()`**: `LoginShellPath`,
  `CodexProcessTransport` and `FlywheelProcessRunner`. Called from a GCD worker it was shown to
  wedge after the child had already exited (sampled 2026-09-27, four concurrent test runs all
  stuck in it), which is why `SystemCommandRunner` moved to a `terminationHandler` + semaphore
  (f703040). None of the three has been seen hanging in the app, but each is the same pattern
  and should move the same way.

**Not yet run or measured:**

- **No live whole-tape run under fd-abduco with claude seats and the isolation flags.** Each
  flag was probed live on its own (claude `--restricted` + `--tools`, codex
  `--ignore-user-config --ignore-rules --disable hooks` + `-c service_tier`), and
  `RoundsLiveProbeTests` ran a codex-only Sketch in-process — but no app-spawned runner has yet
  taken a tape to review with claude seats under the full flag set. That is
  `docs/FLYWHEEL-INTAKE-CHECKLIST.md`'s "Plan from scratch" job (including its Full plan variant
  and the `.quillmap/` check). State on 2026-09-28: the maintainer's one real run (the larkOS intake,
  `~/Library/Application Support/Flight Deck/intakes/7C3A9E52-…/`, Full plan) has two
  checkpoints (Draft ×4, Synthesis), status `stopped`, with Refine 1 started and stopped — so
  no tape has yet reached Encode, Polish or review with real claude + codex agents under the
  flag set. Read that intake; never write it.
- **Main-thread cost during a run is unmeasured.** The tick stats `tape.json` per shaping intake,
  decodes it when it moves (every heartbeat of a running tape), reads `commands.jsonl` for a
  waiting tape, and probes the runner socket; heartbeat-only changes are no longer published.
  None of it has been timed against a live app mid-run.

**From the live Sketch probe** (`RoundsLiveProbeTests`, codex `gpt-5.6-luna`/`low` in every
seat, 2026-09-27 — it reached review first time, 277 s, ~452k input / ~19k output tokens):

- **Cheap reviewers propose at line granularity.** The one refine round proposed 64 changes to a
  141-line draft (all 64 agreed; the plan came out at 85 lines), and the encoder turned a
  one-flag intent into 11 new beads and 18 edges — against a scratch project with no code, so
  the plan hedged with discovery/bootstrap beads. Not a schema problem; a prompt-calibration
  one worth watching at real fidelity before anyone reads the change count as a convergence
  signal.

**From editable plans and anchored notes** (engine only, 2026-09-27):

- **A mid-round edit carries forward only on a clean merge.** `git merge-file` treats adjacent
  changes as a conflict, so an edit on the line right next to one the round changed leaves the
  new head clean and sets `editConflict`; the edit stays on its old checkpoint for the human to
  reapply. The merge base is the plan the round actually read (the generated plan, or the edited
  one when edits already existed at round start), so edits the round already built on are not
  merged twice. An edit sent to the old head after the round has landed (a view that hadn't
  switched yet) is stored there and feeds nothing — the UI should follow the head.
- **`editPlan` carries the whole plan, and `commands.jsonl` never shrinks.** `appendCommand`
  re-reads every line to pick the next `seq`, so a UI that sends an edit per keystroke on a
  large plan makes each append slower. The editor as built commits on end-of-editing or after
  2 s idle (`EditPolicy.idle`, `PlanTextView.swift`), never per keystroke — but each commit is
  still the whole plan, and a long session of edit bursts still grows the file without bound.
  Compacting acked lines is the fix if appends ever show up in a profile.
- **The lost-edit check is line-exact.** A round that keeps an edited line but reflows it (or
  moves one word) counts it as lost; the warning over-reports rather than under-reports.
- **No views — FIXED by the planning UI redesign (2026-09-28).** The editable plan with its
  edit layer, per-hunk and Revert-all, anchored notes and the notes rail are built under
  `Sources/FlightDeck/Intake/Planning/PlanEditor/` on exactly these seams. What is left of them
  is in the planning-UI and "unverified in the GUI" sections below.

## From the planning UI redesign (2026-09-28), the views landed on top of the round engine

**Not yet tuned:**

- **Quiet/stall/convergence thresholds are named constants, not tuned values.**
  `SeatRowModel.Thresholds` (quiet 30s, stalled 90s) and `ConvergenceSeries.Thresholds`
  (`convergingRatio` 0.6, `agreeDrop` 5, `growRatio`/`growMin` for the "growing" diverging
  reason) ship at spec-picked defaults — spec §12 calls this out by name as next-plan scope,
  deliberately not tuned against real runs here.

**Known gaps in the as-built views:**

- **Convergence fold is O(rounds) per redraw, not incremental.** T5's fix report measured it at
  1.46s off-main per landed round on a 30-checkpoint/17.5KB tape — folded once per round landed,
  not per keystroke, so it doesn't cost a running UI anything today, but it re-walks every prior
  checkpoint each time. Worth an incremental fold (carry the running tallies forward from the
  last cycle) once tapes regularly run longer than 30 rounds.
- **The live slot doesn't grow.** Spec §5 says "the live slot shows the playhead and grows";
  `BoardModel` gives every slot an equal share of the tape's width instead, and there is no
  honest progress fraction to grow it by (T7, deferred as ruled — the seats-done fraction lives
  with T6/T8's work, not T7's).
- **The heatmap can't align to a scrolled tape.** At a narrow pane where the departures board's
  own tape is wider than the pane and scrolls, `slotColumns` returns nil, so the heatmap packs
  its own columns after the name column instead of tracking the tape's actual scroll position
  (T13).
- **`BILLED` covers only the round in flight.** `LCDModel.billed` sums `SeatRowModel.cost`
  across the *current* round's finished seats — the only place a cost is known, since only
  claude states one and only once a seat finishes. Checkpoints record no cost, so there is no
  run-total figure to fall back to across rounds; a dash means "nobody in this round has said
  yet", not "free". The raw figures do survive: each claude seat's `runs/<run>/activity.json`
  keeps its `costUSD` after the round lands, so a run total for claude seats is a fold over
  `runs/`, not new recording; codex seats have tokens only. The coverage design
  ([FLIGHT-CONTROL-COVERAGE-HANDOFF.md](FLIGHT-CONTROL-COVERAGE-HANDOFF.md) §2.8) needs the same
  fold for cost per accepted change.
- **Esc inside the plan editor may not reach the heatmap.** `NSTextView` binds Esc to
  `complete:`, not `cancelOperation:`, while the editor has focus, so `.onExitCommand` may never
  fire there even though it closes the heatmap correctly with focus anywhere else (T9b). The
  pane-wide `.onExitCommand` (`IntakeDetailView.swift`, "Esc closes the heatmap from anywhere in
  the pane") landed, and closes the heatmap, then the finished-round panel — but whether it
  fires with the editor as first responder is still only a GUI question. If it doesn't,
  `PlanNSTextView` could forward Esc while the heatmap or panel is open.

- **Typing flushed as the plan reaches review can be dropped (final review #15, recorded, not
  fixed).** `PlanTextView.dismantleNSView` commits the last idle-debounce window of typing when
  the editor goes away, through `IntakeService.send`, which refuses anything but `.shaping`
  (`guard intake(id)?.state == .shaping`). When the runner lands the last round and
  `finishShaping` moves the intake to `.review` in the same tick that tears the editable plan
  down (the plan turns into the read-only final plan), the flush arrives after the state
  change and is silently dropped — up to the last ~2 s of keystrokes, only if they were typed
  in the moment review arrived. Review Focus 3 ("no keystroke is lost") does not hold in that
  window. Ruled a narrow race not worth a fix now; the remedy, if it shows up in use, is to
  surface the dropped text (a note on the final plan, or a banner offering to copy it) rather
  than let `send` accept edits after the change set was encoded from the plan.

**Resolved in the final review:** the release sheet's footer, button and header no longer count
different things — `ReleaseCounts` is the one count ("Release 3 New Tasks" over "3 new tasks ·
2 edits · 2 dependencies"), and the header says "N dropped" instead of "N of M selected".

## Codex control-socket grant (2026-09-26)

- **It depends on an experimental codex feature.** `CodexControlAccess` needs
  `--enable network_proxy` and the `permissions.<profile>.network.unix_sockets` map. Codex
  labels `network_proxy` experimental, so a release can rename or drop it with no warning.
  Verified on codex-cli 0.155.1 and 0.157.1, so `CodexVersionProbe.controlAccessMinimumVersion`
  is 0.155.1 and an older codex gets no flags. Raise the floor, never lower it, without a live
  run of the guard on the older version.
- **If the live guard fails** (`testControlSocketGrantConnectsWithoutOpeningTheInternet` under
  `./scripts/test-codex-live.sh`), read which assertion failed:
  - *The control* (`:workspace` connected without the grant): codex now allows unix sockets by
    default. The grant is not needed, but check that the internet is still blocked before you
    remove it.
  - *The connect*: every codex tab's `flightdeck` now exits `77`. Probe the new codex with
    `codex sandbox --help` and a manual `codex sandbox … -P flightdeck -- python3 client.py`,
    find the new spelling in codex-rs `sandboxing/src/seatbelt.rs`, and fix
    `CodexControlAccess.launchArguments`. Do not fall back to `danger-full-access`.
  - *The sibling socket* (`other.sock` connected): codex now treats a `unix_sockets` key as
    wider than the file. This is serious: in the real state dir, `answer-trigger.sock` is
    unauthenticated and can press Return in any tab. Stop injecting the flags (return `[]` from
    `launchArguments`), or move the control socket into its own directory and key that.
  - *The internet check* (1.1.1.1:443 connected, or failed without `EPERM`): either the grant
    now opens general network access, which is the serious case — stop injecting the flags
    (return `[]` from `launchArguments`) until the grant is narrow again, and accept exit `77`
    in codex tabs meanwhile — or the Mac is offline, in which case re-run it online.
  - *The proxy check* (a request through codex's `http_proxy` succeeded): the proxy now
    allows hosts by default. Treat it like the internet check.
- **A tab that predates the grant keeps its old launch line.** Reopen it to get the flags.
- **A user-chosen codex sandbox gets no grant**, on purpose (codex rejects `sandbox_mode` with
  `default_permissions`). Such a tab's agent always sees exit `77`.
- **TUI tabs probably get per-host network approval dialogs, and nothing handles them.** With
  `network.enabled=true`, a proxy-aware tool (curl, pip, npm, git over https) in a codex tab
  goes through codex's proxy. Codex 0.157.1's source sends a host the proxy does not allow to
  an approval decider whenever the approval policy is not `never`, which is the case in a
  `codex resume` TUI tab. So the tab should show a "`<host>` is not in the allowed_domains" /
  `network-access <host>` dialog. This is read from the source only: the one live turn ran
  `codex exec` with `approval: never` and saw a plain 403. `CodexDialogDriver` has no fixture
  for this dialog, and the phone's answer path has never seen it. Next step is the maintainer's, in the
  GUI: in a codex tab, have the agent run `curl -sS https://example.com`, capture the dialog's
  screen text as a `CodexDialogDriver` fixture, and try answering it from the phone.
- **Quoting limits of the typed launch line.** `ClaudeSession.shellQuoted` targets POSIX
  shells only. fish collapses `\\` to `\` inside single quotes, so a state-dir path containing
  `\` silently loses its TOML escape under fish and the grant breaks (the key is wrong, or
  codex rejects the TOML). `CodexControlAccess.tomlEscaped` also does not escape control
  characters. The default path (`~/Library/Application Support/Flight Deck/control.sock`)
  contains neither, so it is unaffected. The round-trip test
  (`testAPathWithSpacesAndQuotesIsQuotedForShellAndToml`) runs through `/bin/sh`, not fish.
  **Shell half FIXED 2026-11-01:** `ClaudeSession.shellQuoted` is now `HostKit.ShellQuote.quoted`,
  which writes `\` unquoted (`'a'\\'b'`), the one form sh, bash, zsh and fish all read as one
  backslash; `ShellQuotingTests` round-trips it through real sh, bash, zsh and fish. The TOML
  control-character gap in `tomlEscaped` is still open.
- **Two live tests were already failing before this branch, and it did not cause them.**
  `./scripts/test-codex-live.sh` on 2026-09-26:
  - `CodexIntegrationTests.testARealResumedTurnAppendsTheTurnRecordsToTheRolloutThreadStartNamed`
    now sees a trailing `.apiError(nil)` after `.turnEnded`. That event comes from the API-error
    work (f4fa03d, 89c4d23); the test's expected event list is out of date.
  - `CodexIntegrationTests.testARestoredCodexTabReattachesAfterAStartCodexFailure` types a bare
    `codex` instead of `codex resume <id>`. Its fixture's rollout path does not exist, so
    `coldCreateCommand` falls back to a fresh launch, which it has done since 443bdc5.

## From tab history and the shortcut overlay (2026-09-27)

- **Back/Forward into a session inside a collapsed project selects a row that isn't drawn.**
  `SessionSidebar`'s `List` only renders rows for an expanded project, so landing
  `selectedSessionID` on a session whose project is collapsed changes the terminal pane but
  leaves the sidebar showing no highlighted row at all — no visible feedback that the jump
  happened. `fi-tab-nav`'s cycling does not have this gap: it already treats a collapsed
  project's header row as standing in for a selected session hidden inside it (see
  `collapsedHomeID` in `cycleSelection`). Two options for Back/Forward: un-collapse the owning
  project as part of the traversal (`goBack`/`goForward` would need
  `setCollapsed(false, forProjectAt:)` alongside the selection write), or land on the collapsed
  project's header, as cycling does, instead of the session inside it. Left to the maintainer's call
  rather than picked here.

## Level 3 swarm: branch strategy (the maintainer's ruling, 2026-09-28 — for when Operate is designed)

- **Default now: one shared main branch per project** — the simplified mode. Agents coordinate
  through Agent Mail file reservations and the pre-commit guard, so reservation-conflict
  visibility (a "contested" session state, why a commit was blocked) is required UI, not polish.
- **Later: configurable per project — worktrees as the advanced mode.** The two modes run
  different processes, not one process with a flag:
  - Worktree mode needs an **integrator** role: a merge coordinator and test runner that brings
    agents' worktree branches back to main (serialize merges, run the suite, bounce failures back
    to the owning agent/task).
  - **Infrastructure stacks:** some apps' stack (servers, databases, services) only runs on the
    one main checkout. Options must include a stack per worktree, a stack for selected worktrees
    only, and a single shared stack, with the integrator testing against whichever applies.
- Design Level 3 so both modes share the task/claim/tending surfaces and differ only in the
  landing path (commit-to-main vs. integrator merge).
- **Built 2026-12-15 (phase 3, below), one branch for each intake, not for each agent.** A project's first
  intake stays on main. Two of the three stack options are built; the stack for selected worktrees is not.

## Flight Control — unverified in the GUI (gathered 2026-09-28)

Every planning-UI behaviour below passed its unit tests and offscreen renders, and none has been
seen in the real app: agents can't drive the GUI (AGENTS.md rule 2), and
`docs/FLYWHEEL-INTAKE-CHECKLIST.md`'s "Planning UI" section (and its "Plan from scratch" job)
has never been walked. Each item is on that checklist; this list is what the build reports
flagged as most likely to differ from the tests. The maintainer's to run.

- **Stop's confirmation defaults to Cancel.** `confirmationDialog("Stop the run?")` in
  `IntakeDetailView.swift` forces Cancel with `.keyboardShortcut(.defaultAction)`, but macOS picks
  a dialog's default itself. Check that Return after ⌘. keeps the round.
- **Tab reaches the CONVERGENCE cell, agent rows and finished-round cards**, and Return/Space
  acts on them (final review #8). The churn lane's NSView markers still can't take Tab focus;
  their keyboard route is the heatmap plus the "Show Versions" VoiceOver action.
- **Opening the heatmap from the pinned bar** scrolls the card into view and the heatmap never
  covers the plan (final review #11, fixed without a live repro).
- **Esc with the plan editor focused** closes the heatmap, then the round panel (see the
  planning-UI entry above).
- **+/− and play/pause show at once with no bounce back** (`TapeOverlay`): measured 0–2 ms
  in-process, never on screen; `startRunner` still spawns on the main actor in the same turn as
  the click (measured ~0 ms, unmeasured in the GUI).
- **The notes-rail close race** (`ProjectViewInspectorLiveTests`) was reproduced offscreen only;
  whether it is the path the maintainer hit in the real window's animation timing is unconfirmed. Check
  ⌥⌘I and Hide Inspector, immediately and after settling, and per-project state across a
  relaunch.
- **A selected intake row's secondary text follows the key-window accent highlight**
  (`IntakeRow.swift`, hierarchical `.secondary`); the offscreen List only draws the gray
  unemphasized selection.
- **The Intakes rail collapse jumps once, then slides** (`IntakeRail.swift`), by design so the
  plan isn't re-laid each frame — judge the feel. The divider is now a SwiftUI `DragGesture`,
  not an `NSSplitView` tracking loop, so whole-plan layout slices can run between drag ticks on
  a 2,000-line plan; drag smoothness is unmeasured.
- **A plain click on a link places the caret; ⌘-click opens it** (`PlanLinks`,
  `PlanNSTextView.clicked(onLink:)`). Whether an editable TextKit 2 view calls
  `clicked(onLink:)` on a plain click, and how caret/drag feel over link text, couldn't be
  synthesized. Same for **VoiceOver activating a link**.
- **Hover cards: the 350 ms intent delay, warm switching and the 500 ms cool-down**
  (`HoverIntent`), the fade/scale entrance, and click/Esc/scroll closing them. Live pointer
  timing can't be reached offscreen.
- **Finished rounds: the panel's height animation, the caret sliding between cards, no flicker
  on the 1 Hz tick, Esc, and Reduce Motion** (`FinishedRounds.swift`). Renders show settled
  frames only.
- **Folding and the section cue:** ⌥⌘←/→ fold with the editor focused, the chevron on hover,
  auto-unfold on Find or caret landing, and the pinned board's "§ N. HEADING" breadcrumb
  appearing only once the heading scrolls under the block (`PlanFolding.swift`,
  `PlanOutline.swift`).
- **One scroll for the plan:** wheel over the plan and over the pinned block scrolls the page;
  the caret stays visible typing or pasting at the bottom and under the pinned block; notes
  bands stay on their text after relayout; Find (⌘F) reveal and IME composition (both go
  through the same `scrollRangeToVisible` override, never run live).

## Flight Control — known gaps and limits (gathered 2026-09-28)

- **Flight Control on the phone — BUILT (superseded 2026-10-02).** This entry said nothing
  crossed the phone link. Intake summaries, detail, plan, transport, default play and notes now
  do: spec [superpowers/specs/2026-09-29-flight-control-mobile-design.md](superpowers/specs/2026-09-29-flight-control-mobile-design.md),
  merged with `fc-mobile-watch` and `fc-mobile-steer`.
- **Only two harnesses, so only two model families.** `Harness` is `codex | claude`
  (`Sources/IntakeKit/Intake.swift:24`), and one reviewer slot serves every Refine round
  (`RoundConfig.reviewer`) — by default always codex, so reviewer diversity is zero. Coverage
  metrics and the shadow probe that would tell the maintainer whether Gemini/Grok/Qwen add anything are
  designed in [FLIGHT-CONTROL-COVERAGE-HANDOFF.md](FLIGHT-CONTROL-COVERAGE-HANDOFF.md).
- **⏹ and notes are not overlaid** (`TapeOverlay.swift`). With ⏹ queued ahead of a + or play,
  STOPS AT can show the old target until the runner acks ("Stopping…" is showing meanwhile).
  The notes rail keeps its own optimistic copy. Play on a paused tape clears a FAILED/STOPPED
  chip at once — intended, but visible.
- **A trim sent with no live runner spawns one to fold it** (the same path `+` takes), so the
  board waits for that spawn before the runner confirms. The engine would also let a trim remove
  a failed round (it doesn't know which round failed); the UI never offers it.
- **Heatmap jump geometry uses estimates.** The offset reads the document clip's height at the
  moment of the jump, and the pinned block's height falls back to 300 pt before its first
  measurement (`PageJump`, onescroll report).
- **A heatmap cell opens Diff vs Previous, not the editor**, so there is no fold to open on that
  path; notes-rail cards have no click-to-scroll action, so a note inside a folded section is
  placed at its heading instead.
- **Folds in the final plan last one editor lifetime.** Past shaping, `IntakeService` drops the
  fold store on its next poll (`PlanFolding`).
- **The versions card still covers text below its heading.** It now hangs below the heading
  line and never covers the line itself (`CardPlacement.Side.belowLine`), but at pane width
  there is no side room, so the lines under it are hidden while it is open.
- **Link rendering quirks.** TextKit 2 ignores `.underlineStyle`, so the ⌘-hover underline is a
  subview, removed on any text change; the ⌘-hover tip covers part of the next line while ⌘ is
  held; relative links resolve against the project, never the plan's own location (it has none
  — the plan lives in the checkpoint store).
- **Hover-card flip is a 2D projection** (`TileFlip`, y-scale by cos θ), because
  `layer.render(in:)` drops 3D transforms and blanked the mid-flip renders. No perspective taper
  on screen; restoring `rotation3DEffect` is one line but loses the render frames. The card's
  event monitor closes it on *any* scroll wheel event in the app while it is up.
- **The Intakes list's expanded width doesn't persist** — it resets per view mount, as it did
  under `HSplitView`.
- **Old tapes mix line-count units.** Rounds recorded before `MarkdownUnwrap` counted hard-wrapped
  source lines; later rounds count about one line per block. Nothing is converted, so churn and
  "N lines" on a pre-unwrap tape jump at the boundary. A soft newline the human types inside a
  paragraph is joined on store (renders the same).
- **A failed tape's idle clock can be up to a minute stale** when it has `failedAt` but no next
  slot: its minute ticks align to `failedAt` while the board counts from the head.
- **`PlanNotesBridge` re-subscribes to enclosing clip views on `attach`**, which runs on every
  view update; an editor re-parented with no update following would miss the outer scroll until
  the next one. Not expected in practice.
- **Finished-round card truncation is SwiftUI tail truncation**, not word-boundary; every field
  is short by construction and none truncated at 184 pt, so it only matters if a field grows.

## Flight Control — tooling and tests (gathered 2026-09-28)

- **`scripts/test-unit.sh` exits 0 when the sharded run FAILS.** It tracks `rc` through the
  shards and the serial lane but never exits with it: the last command is the
  `echo "** SHARDED UNIT RUN … **"` banner, so the script's status is the echo's. Every caller
  (agents, `&&` chains, any future CI) sees success on a red run; today the only reliable signal
  is reading the final PASSED/FAILED line. Fix: `exit "$rc"` after the banner. (The
  `FD_TEST_FILTER` path ends in a bare `exit` right after xctest, so it keeps xctest's own
  status and is unaffected.)
- **`CodexPinReconcileTests.testATickInTheGapBeforePassNowResumesCannotOverlapItsOwnPass` flaked
  once under a full sharded run**, although its class is already in the serial lane
  (`scripts/test-serial-classes.txt`). It passed alone three times and on the rerun. The serial
  lane runs after the shards, so the load it saw was the machine's, not a sibling shard's — if it
  recurs, give it a flake-hunt loop rather than rerunning the suite.
- **`ProjectViewInspectorLiveTests` probably flashes titled windows on the real screen.** It
  parks a plain titled `NSWindow` at −10,000 (`ProjectViewInspectorLiveTests.swift:130`); AppKit
  constrains a titled window onto a screen when it is ordered front, which the rail work caught
  happening. Move it to `ParkedWindow` (`ProjectViewIntakeListLiveTests.swift:188`, overrides
  `constrainFrameRect`).
- **The phone target has no terminology guard.** `TerminologyGuardTests` scans
  `Sources/FlightDeck` and `Sources/IntakeKit` only, so a "bead", "seat" or "Flywheel" in a
  `Sources/FlightDeckMobile` string would ship. Matters as soon as Flight Control reaches the
  phone; extend the scan (and run it under `test-ios.sh` or read the files from the mac suite).
- **Two render fixtures still say "seats failed after 3 retries"** —
  `SplitFlapTextRenderTests.swift:30` and `DeparturesBoardRenderTests.swift:41`. Synthetic
  diagnosis text no production path generates; cosmetic, but it is what the renders show.
- **The link tests were written with the code, not red-first** (`PlanLinksTests`); the
  scripts-open-in-editor follow-up was red-first.
- **The `flywheel-intake` branch, its worktree (`.claude/worktrees/flywheel-intake`) and the
  `.superpowers/sdd/2026-09-27-planning-ui-redesign/` workspace still exist** after the merge to
  master. Deleting them is the maintainer's call.

## Flight Control — next phases (gathered 2026-09-28)

- **Coverage × fidelity — BUILT 2026-09-29 (see the round-engine section above).** Originally: Metrics for whether the reviewing families have
  searched the plan's issue space (capture–recapture over accepted changes, per-family marginal
  yield), fidelity presets as coverage budgets, a convergence-AND-coverage stopping rule, and a
  shadow probe for trying Gemini/Grok/Qwen on frozen checkpoints — which needs a harness beyond
  claude/codex (an OpenAI-compatible endpoint, say). Handoff:
  [FLIGHT-CONTROL-COVERAGE-HANDOFF.md](FLIGHT-CONTROL-COVERAGE-HANDOFF.md).
- **Flight Control on the phone — BUILT (see "known gaps and limits" above).** Originally: Handoff:
  [FLIGHT-CONTROL-MOBILE-HANDOFF.md](FLIGHT-CONTROL-MOBILE-HANDOFF.md).
- **Level 3 "Operate" — BUILT and MERGED to master (1a3e3d79, 2026-10-06), GUI-unverified.**
  Five specs: overview and contract
  ([L3-0](superpowers/specs/2026-10-04-flight-control-l3-overview-contract-design.md)), routing
  ([L3-R](superpowers/specs/2026-10-04-flight-control-l3-routing-design.md)), capability index
  ([L3-I](superpowers/specs/2026-10-04-flight-control-l3-capability-index-design.md)), usage and
  rollover ([L3-U](superpowers/specs/2026-10-04-flight-control-l3-usage-rollover-design.md)) and
  swarm ([L3-S](superpowers/specs/2026-10-04-flight-control-l3-swarm-design.md)). The four
  sub-branches (`l3-routing`, `l3-index`, `l3-usage`, `l3-swarm`) are merged into `l3-integration`,
  and `FlightControlComposition` (installed in `FlightDeckApp.makeStore`) builds the one real
  graph. Merged to master 2026-10-06 (fast-forward to 1a3e3d79); nothing has been swapped into /Applications.
  The maintainer's checks are [FLIGHT-CONTROL-L3-CHECKLIST.md](FLIGHT-CONTROL-L3-CHECKLIST.md)
  (eight tasks), run against a Release build.
  - **UI runs (2026-10-06, `l3-integration` @ 4db609f0):**
    `RoutingUITests` 4/4 PASS (the first execution on any branch); `CapabilityIndexUITests` PASS
    (first execution, opt-in via `TEST_RUNNER_INDEX_UI=1`); `CapacityUITests` PASS;
    `SwarmUITests` 2/2 PASS. Re-run the same day on the UI-test Mac (macOS 15.7) through
    `scripts/smoke-remote.sh`, all passing: `RoutingUITests` 4/4, `CapabilityIndexUITests` 1/1,
    `CapacityUITests` 1/1, `SwarmUITests` 2/2. UI tests are no longer run on this Mac; they run
    only on the UI-test Mac. The final-review fix wave changed `CapacityUITests` (the confirm toggle
    is now asserted disabled) and has not been re-run there yet. Caveat: `SwarmUITests` runs under `-FlightControlFixtureBackend`,
    which skips `FlightControlComposition`, so the UI suites do NOT exercise the real joined graph.
    The joined graph is covered by `SwarmEndToEndTests` and the `FlightControlL3/Integration` unit
    tests, against faked `br`/`am` and tabs. A real-stack GUI run is the maintainer's checklist.
  - **What integration added beyond the merge** (each has a test; see the spec as-built sections):
    - Retiring an agent honors the exit delivery: a failed exit is the terminal phase
      `.stopFailed` (not `.failed`, which would spawn a second replacement). The swarm still
      records the new agent (it holds the task); the driver keeps the old lease while the old
      tab exists and releases it once the tab is gone.
    - Hand-off confirmation does not block the pass. `HandoffDriver` is the
      `HandoffDecisionSink`. **"Confirm hand-offs" is disabled until a confirm surface exists**
      (`CapacityPreferences.confirmSurfaceExists`): nothing can answer a confirmation yet, so with
      it on every over-limit agent waited forever on its exhausted account. Settings greys the
      toggle out and `handoffSettings.confirm` reads false whatever is stored. To enable it, build
      a surface first: phone Confirm/Decline on the swarm agent row when `handoffPending` is set
      (`FleetModel.decideHandoff` exists with no caller), or a Mac notification action.
    - A hand-off spawn that fails after its tab exists closes that tab (`ContractSpawn`), and the
      task is returned to open before it is claimed back for the old agent.
    - A stopped swarm is not handed off mid-pass (pause and drain still hand off).
    - The driver waits on a deleted pool with the swarm's reason instead of spilling.
    - An absent Observe projection reads as "reservations unknown", not "held none".
    - A `-FlightDeckResetState` run writes the hand-off log to a scratch file.
    - The launch sheet's Override picker offers only agents enabled in Settings.
    - Hand-off prompts list the old agent's file reservations. An unreadable lookup says so
      instead of claiming "held no file reservations".
    - A handed-off tab is marked finished and Flight Control stops driving it (no prompt, claim
      or reuse). The user's keyboard is not blocked.
    - A fresh router per launch and per spill, so a rule edited after launch applies.
    - Spill and the launch sheet's catalogs follow Settings (a disabled agent is never a target).
    - One hand-off pass per tick over all swarms; the task is held during a hand-off; the old
      claim goes back to open before the new agent claims; the driver is the only owner of the
      old lease.
    - A block naming a deleted pool waits with "pool <id> no longer exists" and never spills.
    - Real meters on swarm rows, observing `UsageService`.
    - The materialized claude plugin copy is refreshed before `/reload-plugins`.
    - Settings: one Flight Control tab with Routing, Capability index, Capacity and Task kinds
      sections (Settings → Flight Control → Capacity); the temporary top-level tabs are gone.
  - **OpenCode routing capabilities** — RESOLVED 2026-10-09 (round 2 opencode): `OpenCodeRoutingCapabilities`.
  - **Still open** (unresolved probe outcomes and deferred minors, carried from every branch):
    - The changed triage/change-set strict-mode schema (`taskKind`/`kindProposal`) WAS probed
      live on 2026-10-05: claude 2.1.289 (haiku) and codex-cli 0.160.0 (gpt-5.6-terra) both accept
      it and return `taskKind`; the app default `gpt-6-sol` was not tried.
    - Probes never run live: codex `effort` and `/new`; reservations time parsed
      from a relative `granted_at`; codex usage-limit `codex_error_info` spellings
      (`RateLimitClassifier.kinds`, now derived from `AgentErrorVocabulary`), so the fleet API-error path may never mark a codex account
      over hard (the 120 s `rateLimitReachedType` read is the authoritative signal); the real
      claude-tab meter (the status line in an FD-spawned tab) against `/usage`; the hook log's
      failed-tool event for claude (transcript used instead).
    - Capability index: the validator trims spaces but not newlines; the proposer proposes the
      bare model for a non-knob bracketed setting; the confidence denominator counts sources that
      returned no data; a model-supplied `retrievedAt` is kept as row provenance; a refresh has no
      timeout or cancel (a hung `claude` leaves Roll back disabled until relaunch); an
      all-sources-failed refresh still writes a snapshot, which can push real ones out of the 12
      kept; the agent model field accepts an empty model and a token cap of 0 and saves on every
      keystroke; `knownCatalogs` is filled only by a refresh in the session; a `prune()` failure
      after a good write reads as a snapshot save failure; the manual-score discount is not
      clamped to 0...1. The routing hint fallback is per-model, not per-dimension: a variant row
      lacking the rule dimension suppresses the hint.
    - Routing: claude full model ids (aliases only); codex's effort knob schema is the union
      across models, so a rule can validate with an effort one model rejects.
      `ProjectViewInspectorLiveTests` failed once in `l3-routing`'s full run (passes on master
      and on the integration branch).
    - Usage: local-pool capacity cannot see load from outside Flight Deck (by design); the claude
      meter now comes from the status line (2026-10-06), so the hook-module rollout switch no
      longer matters; managed settings that set a status line override ours and leave the account
      with no claude meter; `spendControlReached`
      is ignored; the silent-status-line check is suppressed by any other reading on the account; a codex
      read that never returns stops that account's polling until restart; the OpenCode transcript
      pointer is now the tab's mirror file, a path (round 2 opencode), so nothing is interpolated; `/usage` shows a third window ("Current week (Fable)") that the status line's
      `rate_limits` does not report either; `UsageService.revision` bumps on every tick, so swarm rows re-evaluate each tick.
    - Swarm: the Observe events lane is a nil stub (activity stands in); the Assignment lane is
      hidden when the tab has no Observe (am) agent row; claude/codex accept only the hard-coded
      `effort` knob; an agent `stop()` retired gets no "done" marker and a stopped swarm's summary
      is not visible; `SwarmService.applyProjections` awaits each project in turn, so one slow
      `br show` delays completion detection everywhere; old phone builds get a `.session` reply to
      `session.new`; "Confirm hand-offs" is disabled until a confirm surface exists (see above).
    - Integration: a failed plugin refresh still arms the reload and records the fingerprint
      (NSLog only); the startup plugin refresh does blocking file I/O on the main thread; the
      debug fixture backend keeps all-harness catalogs (its router never spills); a `stop()` that
      lands after the hand-off spawn started can still release the old lease twice (the ledger
      ignores the second; a stop before the spawn is now refused); a stop mid-pass shows the
      generic "Hand-off failed … tries again" notice although no retry follows;
      a hung `onTick` stops all hand-offs; the hand-off claim conflict was inferred from a fixture,
      not live `br`; the hand-off rig opens claude tabs for codex blocks; Settings'
      `.id(project)` rebuilds Capacity drafts on a project change; `PreferencesOpener` cannot
      select a Flight Control section; the awaiting agent is not re-Escaped if it resumes work
      during a pending confirmation; the swarm drawer pixel test captures the first render without
      settling; the task-level hold test (`testATaskInHandoffIsNeitherClaimedNorTreatedAsReopened`)
      never ran red against the unfixed code (proved by mutation only); Tasks 9 and 10 were not
      shown failing first; OpenCode now feeds `AgentOutputScan` from its mirror (round 2 opencode).
    - Test flakes seen under load, each passing alone: `PlanEditorKeystrokeTests` frame budget
      (16.1 to 16.7 ms), `PlanningRenderTests.testASeatBeatRedrawsTheLiveCardAlone`,
      `DelegationLifecycleTests.testUnknownRunFromTheHostEndsTheRunAsDied`,
      `OpenCodeRuntimeTests.testABlockedLineInAMirroredReplyIsReported` (seen 2026-10-12 in a
      full run: the blocked signal list came back empty; 11/11 alone).
      `ProjectViewInspectorLiveTests.testOpeningTheInspectorSettlesWithEveryColumnDrawn`
      (seen 2026-10-12 in intake-archive's full run: detail/inspector re-evaluated twice, not
      once; 5/5 alone).
    - `testASeatBeatRedrawsTheLiveCardAlone` was hunted before the merge: 0/100 failures run alone
      (25 idle + 25 under full CPU load, on both l3-integration and master, interleaved). The
      full-suite failure is `clarifications: 1` plus a stray `liveCard: 1` in the publish window
      (`PlanningRenderTests.swift:370`): the seat beat's redraw lands after the test's fixed 0.5 s
      wait and spills into the next measurement. A timing leak in the test, not a Level 3
      regression; the fix is to settle on a condition instead of a fixed sleep.
  - **Still deferred (Level 3 follow-on, unchanged):** the remaining tending actions (reclaim and
    respawn a stuck task, "fresh eyes", "reread AGENTS.md", a tend-cadence nudge), the Agent Mail
    inbox anchored to tasks. (The task-graph convergence gauge shipped with the task views, 2026-11-02:
    the released bar's "Released: …" gauge over live status.) Unresolved: whether
    `AgentAdapter`/`AgentKind` should share `ntm`'s agent taxonomy, and whether `ntm serve`'s
    event stream is worth a transport spike ([FLYWHEEL-SPIKE-FINDINGS.md](FLYWHEEL-SPIKE-FINDINGS.md)
    already ruled it out as FD's own runner).

## Ask threads, planning v2 P1 (2026-10-31)

**Out of scope for planning v2** (spec §2), recorded here as P1 lands:
- d2-language and image-model providers;
- pins on the phone;
- a live MCP front end for thread actions;
- re-running a planning stage from a thread;
- checking a built UI against its comp after implementation;
- moving a note forward onto text that replaced its quote.

**Open, from the P1 reviews and rulings:**
- ~~**Confine every adapter's reads to the repo and the workspace.**~~ **Closed (wave 2, stream
  C).** Every round seat, thread turn and triage agent runs inside `AgentSandbox`
  (ARCHITECTURE.md, "Agent confinement"); grok and OpenCode threads got their shells back.
  The security review's fix round (2026-11-04) closed git config execution, credential re-exec,
  the ssh-agent and local sockets, `br` reads (a throwaway task database per launch) and the
  unwrapped `agy models` preflight (spec, "Errata: wave 2 confine", C-R8 to C-R12).
  Still open beside it: the rule compiler and the capability-index refresh spawn agents
  unwrapped (not planning agents). Grok's integrator-shaped write turn writes nothing, with or
  without the sandbox (measured 2026-11-04: it ends "cancelled"), so it predates the sandbox.
  The re-review's round 2 (2026-11-04) closed the task copy's link following, loopback, bare
  repositories, in-process login reads and the CLIs' writable homes (spec C-R13 to C-R18).
  Still open:
  - **agy is refused as a planning agent** until its file tools can be kept out of `~/.gemini`
    (measured: they read a decoy there; it has no flag or per-run policy that confines them).
  - **N-3: any process reads other same-uid processes' environments** (`KERN_PROCARGS2`);
    seatbelt cannot close it. Waiting on the maintainer: a separate macOS user, or accepted and documented.
  - **codex's `auth.json` is not writable inside the sandbox,** so a token refresh during a
    confined turn cannot be saved; if codex rotates its refresh token there, the user's next
    codex session may have to log in again. Not measured (no token was near expiry).
  - **codex's `shell_snapshots/`** stays writable for new files (round 3 protects every snapshot
    already there). A snapshot another session creates during a confined turn is not protected
    until the next launch. LOW, and closed by the containers (stream F).
  - **IPv6 egress is denied** (round 3): planning agents on an IPv6-only network cannot reach
    their APIs.
  - **Triage's failure message** does not yet name a withheld login (round seats and thread
    turns do).
- **`.invalid` callers pass every command at the `.full` scope level**, as a tab does. Accepted:
  `.full` is the user's explicit grant to all callers. A thread agent and a round seat carry
  `thread-agent:none` (`.invalid`), so under `.full` they reach what any tab reaches.
- ~~**Triage agents carry no `FLIGHT_DECK_CALLER`.**~~ **Closed (wave 2, stream C):** triage
  carries `thread-agent:none` like seats and thread agents (`SystemHeadlessRunner`).
- **ThreadRunner resolves no accounts.** Turns bill what the round runner's `accounts.json`
  says; an agent the round config does not use runs on its built-in home, and no pool lease is
  held for a turn while no round runner is live.
- **A pending diff moves onto a newer round only on its thread's next turn.** An accept before
  then lands on the head when the passage is still there exactly once, and is `diff_stale`
  otherwise. ThreadRunner could rebase pending diffs when it sees the head move, turn or not.
- **The child-process test harness** (`LockedAppendTests`'s two appending processes) finds its
  helper through the xctest host's bundle layout; a change to how test-unit.sh loads the bundle
  breaks it before it breaks anything real.
- **Runner refusals of `viewing` and `host.list`** (Stream B): revisit if a runner ever needs a read.
- **The P1 GUI is unverified** until the maintainer runs `FLIGHT-CONTROL-PLANNING-V2-CHECKLIST.md`, P1.

## Visual blocks, planning v2 P2a (2026-11-01)

**Before P2b serves any page an agent wrote:**
- **The Mac `VisualWebView` needs a block-everything `WKContentRuleList`.** Today the scheme
  handler serves only manifest-listed `fdvisual://` files and cancels every other navigation, and
  Mermaid is the only page. A page a provider or an agent writes could still ask for an `http`
  subresource; the phone's viewer already blocks every non-`fdvisual` load with a rule list. Do
  the same on the Mac before P2b.

**Open, from the P2a reviews and rulings:**
- **Rendering an old checkpoint from pinned blobs.** A comp revision is final only once its
  export and snapshots are stored, and release, the phone and thumbnails read the stored export,
  never re-export (the canvas session's ruling: export-checkpoint refuses `version_missing` once the
  app's renderer moves on). Drawing an old revision again from its pinned sources is not built.
- **Every release commits a docs folder** (`docs/plans/<slug>/`, D14 and §12, ruled for V4): one
  commit in the user's repo per release that changes the plan. A project that is not a git repo
  cannot be released until it is one.
- **A cancel after the export commit** would leave the plan committed with no tasks written
  (`IntakeService.runRelease`). Nothing cancels a release today; if something starts to, it must
  either finish the tasks or say the plan is committed without them.
- **The release export reads every exported byte** (up to 10 MB a file) whenever the review is
  read (`IntakeService.reviewModel`, for the review bar's details). It runs off the main actor. Since
  the task views (2026-11-02) the read re-runs on a confirm or a review edit (drop, restore, field,
  dependency), 300 ms after the last of a burst (`IntakeDetailView.reviewDebounce`), not on a
  rating.
- **Adapters that cannot read images** get the snapshot path in the catalogue anyway; the
  `image.read` cell in `test-adapters.sh` (spec §11) is not built.
- **The P2a GUI is unverified** until the maintainer runs `FLIGHT-CONTROL-PLANNING-V2-CHECKLIST.md`, P2a.

## Plan comments from the phone (2026-09-30)

- **Phone comments never reached the agent — FIXED.** Plannotator's `POST /api/deny` gives the
  hook exactly `body.feedback` and never reads its own annotation store; the `# Plan Feedback`
  document the browser's "Send Feedback" sends is built client-side by the browser. So a comment
  posted to `/api/external-annotations` showed in the gate's sidebar and the agent read only
  "Plan rejected by user". `PlanGateService.resolve` now reads the gate's store (falling back to
  what this Mac posted) and sends `PlanFeedback.compose`, the browser's own format, as
  `feedback`. Verified end to end against a live `plannotator` 0.27.8 gate: the hook's deny
  message carried every pinned and global comment plus the footer note.
  (`a35207e`, reverted in `dcc80a7`, had blamed the endpoint: `/api/deny` 404'd there because
  that probe hit a non-plan Plannotator server. On a plan gate it answers 200.)
- **Approve cannot carry words — a limitation, not fixable here.** Plannotator's allow decision
  for Claude Code has no message field (Plannotator itself links anthropics/claude-code#16001),
  so a note or comments on an approved plan are saved with the plan but never reach the agent.
  The phone now confirms before an Approve that would drop them and offers "Request changes"
  instead, as Plannotator's browser does. Revisit if Claude Code's `PermissionRequest` allow
  decision gains a message.

## From remote hosts, sub-project A: host foundation (2026-10-05)

Pairing, a live link to each host, and `flightdeck host ls|info` landed on branch
`host-foundation`, now merged to master (plan: [the host-foundation plan](superpowers/plans/2026-10-04-host-foundation.md)).
What is open, in the order it will bite:

### Not built, not done

- **MUST-FIX before the first `hostd-v*` publish: installer hardening.** Three items, none optional:
  wrap `hostd-install.sh`'s body in `main()` (called on the last line) so a truncated `curl | sh`
  runs nothing; have `build-hostd-linux.sh` write `installer.xcconfig` only after a full
  two-architecture build (a partial run writes a digest the published release cannot match, and
  the Release app then embeds a command that fails its own checksum); and require an `https` asset
  base on the app side before the Add Host sheet shows a command. Publishing without them ships a
  pasted command that can half-run or point at plain HTTP.
- **Spec §5 is not fully met.** `flightdeck host info` reports no simulators and no screen state
  (locked, asleep, logged out), and `flightdeck host ls` shows no tools and no workspace sizes.
  `HostInfo` carries neither; both need new fields (additive, so a minor-version bump) and a
  probe on each hostd.
- **Forgetting a host while it is online does not revoke on the host (§3.5).** Hosts → Forget
  drops the controller's key and record, but the host keeps the slot until its owner revokes it
  (Hosting tab, or `flightdeck-hostd controllers` then `revoke` on Linux). The spec wants Forget to
  send a revoke over the live link first; there is no such request on the wire yet.
- **`flightdeck host update` (spec §3.4) is not built.** The major-version refusal and its
  "Update Flight Deck on <name>" message are; the command that pushes a new hostd to a host is not.
  Until it exists, updating a Linux host is re-running the pasted installer.
- **The hostd release is unpublished.** `build-hostd-linux.sh` makes the assets; nothing uploads
  them. The Add Host → Linux sheet says the installer is not published until a Release build embeds
  the digest. Publishing `hostd-v<MARKETING_VERSION>` is the maintainer's step (HANDOFF.md, "Releasing the
  Linux host").
- **x86_64 has never been built.** The `swift:6.3-noble` amd64 image pull hangs in OrbStack, so
  `build-hostd-linux.sh x86_64`, `build-boringssl-linux.sh x86_64` and the `#if arch` branch in the
  package are untested. A release needs both; do not publish on aarch64 alone.
- **Linux has no Bonjour without `avahi-publish`.** The hostd publishes `_fd-host._tcp` and
  `_fd-host-pair._tcp` by running it. A minimal server or container has none, so the user types the
  address into Add Host → Linux. Pair-by-address dials 47411, which both hostds now bind, so it
  reaches a Mac host too (Add Host → Mac has its own address field). A Mac whose 47411 is taken
  falls back to an ephemeral port, shown on its pairing sheet; the controller must then type
  `address:port`. Not done: retrying 47411 in the background once it frees, so a long-lived
  squatter costs every window that one extra step.
- **The pairing sheet's address list is never verified end to end across a real tailnet.** Unit
  tests drive `HostPairingAddresses.list` and the paste parse with fixed inputs, and loopback
  proves an address-only controller pairs at `127.0.0.1:47411`; a second Mac over Tailscale is the
  maintainer's check. The list is gathered once per arm, so an interface that changes while a
  code is up is not reflected until the next code.
- **The GUI end-to-end checklist is the maintainer's.** Agents cannot run it here (AGENTS.md rule 2). The four
  checks: pair a second Mac (Settings → Hosting on the target, Hosts → Add Host on the controller,
  `flightdeck host info <name>` lists Xcode versions); revoke from the host's Hosting tab (controller
  shows offline within seconds, reconnect refused); pair a Linux box with the pasted command; move
  the laptop from Wi-Fi to Tailscale and see the host return online with no re-pairing. For the
  last one, check `hosts.json` holds the host's `100.x` address *before* leaving the LAN: hosts now
  advertise their own addresses in `helloAck` (ARCHITECTURE.md, "Reaching a host off the LAN"),
  which is unit-tested against a scripted network only.
- **P3 (does XCTest UI run from a hostd LaunchAgent?) is still unverified.** Sub-project C built
  screen runs on that assumption but could not run the probe; see the next section.
- **Sub-project C landed** (next section). Deleting `workspaces/<slot>/` on revoke did not: it is
  listed there. B and D get their own specs.
- **Never run against real hardware:** the Linux systemd path is tested only against stub
  `systemctl`/`loginctl`; the installer's tarballs are not reproducible (two builds differ).
- **The full macOS suite has no baseline for this branch.** Task 2's full run showed about 11
  failures in unrelated classes (editor and planning timing budgets) at a load average of ~300;
  nobody ran `56fc926` quiet to prove they are load. Baseline when the machine is idle.

### Deferred minors, by area

**Pairing and the admin socket**
- `PairingWindow` has no per-window attempt cap of its own; the 3-attempt limit lives in each
  transport's responder.
- Admin socket: `writeAll` with `n == 0` leaves a stale `errno`; the accept loop spins without backoff
  on a persistent accept failure; `acceptThread` is not nil'd after `stop()`.
- Admin socket: two hostds starting simultaneously can race between the liveness probe and the
  unlink. A full Darwin backlog may report `ECONNREFUSED`, so `requireDead` could misjudge a
  saturated live server, and the EAGAIN comment is not accurate for Darwin.
- Linux `pair`: Ctrl-C's bare `cancelArm` can cancel another `pair`'s newer code; a bind failure on
  47411 is reported as "code expired".
- Linux hostd: SIGTERM while a window is armed orphans the `_fd-host-pair` `avahi-publish` child
  (`exit(0)` skips the `defer`).
- **Late pairing: a lost race leaves the controller holding a dead key.** NEITHER hostd consumes
  the window before the seal: both transports seal and send first, and only then (from the
  seal's send completion) consume the window and store the controller. If the code was replaced,
  cancelled or expired while that exchange was in flight, the consume fails, nothing is stored
  (the macOS hostd also revokes the slot at once), and the controller holds a key the host never
  accepts — it shows the host as paired and never gets online. The race is narrow: the exchange
  has to straddle a re-arm, a cancel or the two-minute expiry. Fixing it means a gate the responder
  consults *before* sealing, which neither `PairingListener` nor `NIOPairingResponder` offers.
  (A second controller sealing from the same code inside one window is closed: both responders
  refuse every confirm after their first seal.)

**Host core and the stores**
- `HostServerCore`: a frame with a known op but bad fields is also labelled "unsupported".
- `ControllerStore.load` returns `[]` silently if the corrupt-aside rename itself fails, and the aside
  name has 1 s granularity. Two `ControllerStore`s on one root are last-writer-wins.
- `HostInfoProbe.runCommand`: a timed-out reader thread stays pinned while a wedged grandchild holds
  the pipe (bounded by the grandchild's life).
- `PeerIdentities.slot(of:)` trusts the caller to call it after `.ready`; the app does.

**Transports (macOS and Linux)**
- A macOS listener that repeatedly reaches `.ready` and then fails rebinds without backoff, and a
  timed-out bind's late `.failed` can double-rebind.

**Controller side (`HostLink`, `HostService`, `HostRegistry`)**
- A host that acknowledges and immediately closes causes a hot reconnect loop: the attempt counter
  resets on the win, and a Bonjour re-add cancels the backoff. Fix: reset the attempt only after one
  stable ping interval.
- `Handle` and `NetworkHostConnection` have no `deinit` teardown when released without `stop()` (no
  leak in the app today).
- The sync-settling pairing driver is retained.
- A hostd's error code is passed through unprefixed into the Mac `err` namespace; the relative-date
  helper is duplicated.

**Settings UI**
- After `.failed` the Hosting tab keeps stale controllers and their Revoke buttons; the revoke
  read-back uses the current generation.
- An in-flight pairing survives closing the Add Host sheet (no `cancelPairing` on disappear), and the
  countdown reaching zero can send `cancelArm` more than once.

**Installer and release**
- The three MUST-FIX items are at the top of this section. Lesser: give a failed
  `systemctl enable --now` its own `die` message.

## From remote hosts, sub-project C: delegated execution (2026-10-05)

`flightdeck run|exec|up|down|restart|sync|ps|wait|logs|stop|diff|apply|recipe` on top of the
paired-host link (plan: [the delegated-execution plan](superpowers/plans/2026-10-05-delegated-execution.md);
as built: ARCHITECTURE.md, "Delegated execution"). Built in parallel tracks C0–C8. Every result
below comes from unit tests, the end-to-end `DelegationLoopbackTests` and the Linux hostd in a local
container; **nothing has run against a real second machine.**

### Multi-word commands and EXTRA_ARGS are quoted for POSIX, and break on a fish host (FIXED 2026-11-01, was open 2026-10-27)

`DelegationService.shellQuote` quoted each word with POSIX single quotes, and hostd runs the
joined string as `$SHELL -lc`. Inside single quotes, fish treats `\\` and `\'` as escapes. So on a
fish host such as m3, `a\\b` arrived as `a\b`, and `a\'b` was a parse error (measured, fish 4.8.0).
There was also no real argv mode: one word after `--` is shell text, and recipe EXTRA_ARGS were
joined into the string. Clients like testq therefore quote everything themselves and inline
their helpers. The analysis, the limits (128 KiB per string on Linux) and a `--file`
helper-shipping design are in
[run argv without shell quoting](superpowers/notes/2026-10-27-run-argv-without-shell-quoting.md).

**Fixed (the note's 4a), in two layers:**
- **Positional argv.** `RunSpec` gained `argv` and `argvPrefix`, and hostd advertises the
  `run.argv` capability. For a multi-word `-- a b c`, a routed command, or a recipe's EXTRA_ARGS,
  the controller sends the words and `LoginShellArgv` execs the login shell with a fixed script
  and the words as positional parameters (`exec "$@"` for sh, bash, zsh, dash, ash, ksh;
  `exec $argv` for fish), so no shell parses a word. A recipe's `run` stays shell text, as the
  prefix. One word after `--` stays shell text, as over ssh.
- **Quoting every shell reads the same.** `command` is still sent beside `argv`, for `ps` and for
  a hostd without `run.argv` (the controller only sends `argv` once the link's hello lists it),
  and for a login shell outside the list above (csh, nu). It is now built with
  `HostKit.ShellQuote`, which writes `\` and `'` unquoted and escaped between single-quoted runs,
  so it means the same under fish. The same function replaced the POSIX-only copies in
  `ClaudeSession.shellQuoted`, `ClaudeFlagQuoting.quoteIfNeeded`, `ToolTemplate.quote` and
  `RouteShims`.

Tests: `ShellQuoteTests` (HostKit) round-trips words with `\\`, `\'`, `'`, spaces, `$`, `(`,
newlines and an empty word through real sh, bash, zsh, dash and fish, both as quoted text and as
positional argv; `ShellQuotingTests` and `DelegationServiceTests` cover the app call sites. The
fish cases skip when fish is not installed.

Not done: the note's 4b (`--file LOCAL=PATH`, shipping a helper without writing it into the
tree) and `--argv` (making even one word an argv) are still design only. The Linux hostd's
capability assertion (`DelegationRouterTests`) was updated but needs Docker to run.

### Unverified live, and the maintainer's

- **P3: does an XCTest UI suite run from the hostd LaunchAgent, and fail from a plain SSH child?**
  The placement of the macOS hostd rests on it. Procedure in [DELEGATION-PROBES.md](DELEGATION-PROBES.md).
- **P4: does `CGSessionCopyCurrentDictionary` report the locked screen reliably from the hostd?**
  The screen preflight (`screen_locked`) reads nothing else. Same document.
- **The spec's manual checks (§10):** a real UI test on a second Mac (the "don't touch" panel shows
  while the lease is held, and a second screen run queues behind the first), and a Linux pairing
  from the pasted command followed by a `flightdeck run` there.
- **The "don't touch" panel and the hostd's AppKit run loop.** The macOS hostd now ends in
  `ScreenPanel.runApplication()` (an `.accessory` `NSApplication`) instead of `dispatchMain()`.
  Unchecked on a real Mac: that it still launches and serves as a LaunchAgent, that the panel draws
  while a screen lease is held, and that it never takes focus from the UI test it guards.
- **`SMAppService` registration of the hostd from an installed build** has never run (sub-project A
  item above); every delegation run on a Mac host depends on it.
- **A routed command in a real tab.** Login-shell startup files do push the shim directory off
  the front (measured with real login shells: 40th of 43 entries under fish, 18th under zsh), so
  the shell now re-prepends `$FLIGHTDECK_SHIM_DIR` after its startup files (fish `vendor_conf.d`,
  zsh `ZDOTDIR` wrapper, bash `PROMPT_COMMAND`; ARCHITECTURE.md, "`delegate.toml` and transparent
  routing"). That is tested against real login shells, not in a Flight Deck tab: check
  `command -v xcodebuild` in a tab of a project that routes it.
- **Linux delegation under a real systemd is unverified.** The idle-sleep assertion is
  `systemd-inhibit`, and the claim that a hostd under systemd reaps zombie grandchildren (unlike a
  container's PID 1) rests on systemd's design, not a run: every Linux delegation test is in a
  `swift:6.3-noble` container with no systemd. Check both on a real host: `systemd-inhibit --list`
  during a run, and a run whose grandchild exits before it.
- **`/reload-plugins` at a busy composer** is queued by claude 2.1.300 as a message ("Press up to
  edit queued messages"), which is why the app sends it only to an idle tab. **A Return lost after
  the command** was not reproduced in a raw pty (52 trials on 2.1.300, with and without gaps, kill
  and yank); the app now sends it only to the tab on screen and reads the box back. **A codex TUI already running** when its skill is installed or refreshed may not see
  it; new tabs do.

### Not built, or out of v1 by decision

- **Revoking a controller does not delete its `workspaces/<slot>/`** on the host (spec §3.5). Its
  checkouts, and any `include`d secret in them, stay until removed by hand or by
  `flightdeck host prune`.
- **Submodules are refused — FIXED (2026-10-08).** Delegation now syncs submodules for the common
  case (ARCHITECTURE.md, "Submodules"): the controller pins each gitlink with its resolved URL, the
  host fetches it into a per-URL cache and places it at its pin, nested ones too. What stays out
  of v1, by decision:
  - **A dirty submodule is refused** (`submodule_dirty`), and so is one whose commit no
    remote-tracking branch or tag contains (`submodule_unpushed`). Only the pinned commit
    travels, so uncommitted work inside a submodule cannot reach the host. Sending it (a
    snapshot commit per submodule, bundled like the superproject's) is the next step if it
    is ever needed.
  - **The unpushed check reads local refs only.** A commit that is on the remote but newer than
    the last `fetch` in the submodule is refused until `git -C <path> fetch`; a commit only a
    local tag holds passes and fails later, on the host, as `submodule_fetch_failed`.
  - **Changes a run makes inside a submodule stay on the host.** They are never in the result,
    `flightdeck diff` or `apply`; the run's output ends with a warning naming the submodule.
  - **The host fetches with its own access.** Its git ignores `~/.gitconfig`
    (`GitRunner(isolated: true)`), so a credential helper configured there is not used: a
    private `https` submodule fails as `submodule_fetch_failed`. `ssh` URLs use the host
    user's keys and agent, in batch mode (no prompts). Credentials in the controller's URLs
    are stripped before they travel, by design, so the controller's token never helps.
  - **A `git://` fetch has no stall bound of its own.** http has a low-speed limit and ssh has
    timeouts and keepalives, but git's own protocol has neither: a hung `git://` server holds
    the fetch until `longTimeout` (an hour) or the run is cancelled, which now kills it.
  - **Submodule caches are not `gc`ed.** `host ls --disk` lists them and `host prune` deletes
    the ones no checkout uses (FIXED 2026-10-08), but the hourly sweep does not run `gc` in
    them, so a cache a checkout still uses keeps every commit any slot ever pinned.
  - **Unverified across machines.** Tested with real git in temp dirs (HostKit's
    `SubmoduleSyncTests`), not with a real second host, and not with this repo, whose
    `vendor/boringssl` URL is on googlesource.com: a host has to reach both that and GitHub.
- **Phones cannot delegate.** Every `delegate.*` from a paired phone is `out_of_scope`: the phone
  has no UI for it, and delegation runs code on hosts. A phone feature needs that decision
  revisited first.
- **Controller scoping on a host is hygiene, not isolation.** Every controller's runs execute as
  the host user, so one paired controller can read `controllers.json` (every controller's key), use
  `admin.sock` to arm, list and revoke, and touch other controllers' `workspaces/` and processes.
  `screen.status` and `queued` events also show another controller's session title and run id, by
  design (spec §6.3). Real isolation would need a user per controller.
- **A service's port forwards are not rebuilt after an app relaunch.** The service is still listed
  and can be downed; its `localhost` ports are gone until `restart`.
- **`exec` still takes a local snapshot** only to learn the workspace identity for
  `run.start apply:false`. `existingCheckout` on the host makes a cheaper identity call possible.
- **`queued(.slot)` always reports position 1 with no holder:** `WorkspaceStore` gives `acquire` no
  queue information.
- **Stale shim directories.** A tab closed while the app was not running (a crash, a hand-edited
  `sessions.json`) leaves `route-shims/<id>/` behind: a few dangling symlinks, never pruned.
- **Spec §8 wording.** The shim runs `flightdeck route-exec <name> -- <args>` and the CLI does the
  matching; the spec says the shim runs `flightdeck run <recipe> -- <argv>`. Same behaviour. **Resolved
  (audited 2026-10-08):** spec §8 already carries the as-built note ("the shim calls `flightdeck
  route-exec`, which matches"), so nothing is left to change.
- **Unknown future `RunEvent` kinds** make the whole `event` frame fail to decode, and `HostLink`
  drops it. Fine for 1.x skew, but adding an event kind is a minor bump older controllers ignore.

### Deferred minors, by area

**Host router and wire**
- **No failure event.** A run that never ran is a synthesized `flightdeck: <reason>` line plus
  `exited(125)`. The line sits at the spool's end without being stored in it, so a re-attach from
  past it sends it again at the new offset (a cosmetic duplicate). **Duplicate FIXED (2026-10-08):** the router
  keeps the offset the line was first sent at, re-sends it only there, and not at all to a
  re-attach from past it. There is still no failure event.
- **No event-send backpressure on the host.** `HostPeer.send(text:)` is fire-and-forget and
  `Runner.events` buffers without limit: replaying a full 64 MiB spool to a slow link holds about
  85 MiB in hostd.
- **`unknown_run` after a hostd restart.** Runs do not outlive the hostd: stopping it stops them
  cleanly (on SIGTERM it downs every service, running its `down` command, and cancels every run
  within launchd's 20 s exit timeout; after a crash it kills the recorded process groups when it
  next starts). The run-to-repo map is in memory, so `run.result`/`run.artifacts` for a run from
  before the restart answer `unknown_run`, and the controller ends that run as died (exit 125).
  `run.ack` carries `repoRoot`, so an ack still reaches the store.
- **The 60 s idle limit counts only channel bytes.** `sync.push`, `run.result` and `run.artifacts`
  fail `host_timeout` after 60 s with no bytes moving, and the host moves none while it unpacks a
  pushed bundle or builds a result bundle. A very large repo could hit it; a host keepalive (credit
  frames while it works) is the fix. A retry heals it (the host finishes `receive` anyway, so the
  next bundle is small). The per-store lock also covers `apply` and the hourly `gc --auto`, so a
  long checkout can stall a second worktree's `sync.push` past 60 s the same way.
- `run.ack` is best effort: an ack lost with its connection leaves the result on the host until its
  24 h expiry, which costs disk, not data.
- `run.result` tells a run still going (`run_active`) by `(runner as? Runner)?.phase`:
  `RunControlling` has no phase query. **FIXED (2026-10-08):** `phase(runID:)` is a `RunControlling`
  requirement, with no default, and the router asks the protocol.
- `port.open` checks the run's owner, not that it is a service still running; a finished run's port
  simply gets `dial_failed`.

**Host workspace**
- **Same-snapshot runs share one checkout** (`Workspace.claimSlot`, as spec §4.6 asks). Concurrent
  runs on one snapshot cross-contaminate each other's result commits, and two `xcodebuild`s in one
  checkout share DerivedData, so the second fails with "database is locked". Sharing only for
  `exec` is worth considering.
- **Host disk grows without bound across worktrees — FIXED (2026-10-10).** Each new worktree got
  up to `pool` full checkouts plus their build output, and nothing aged them out: the jeeves Linux
  hostd reached 100% disk with 60 GB of checkouts of one repo, most for worktrees long gone. The
  hourly `gc` now deletes slots idle past `checkoutIdleTTL` (3 days) by their `.fd-last-used`
  marker, then evicts unleased slots oldest first while the state root's volume is below
  `max(15%, 10 GiB)` free (ARCHITECTURE.md, "Checkout retention"). What stays open:
  - **A slot from before markers falls back once** to its worktree index's mtime (its last
    apply), then the slot directory's mtime, and that time becomes its marker. A checkout that
    was leased often but rarely re-applied (the same snapshot run again and again) reads older
    than it is on that first pass and may go a little early; the next run rebuilds it.
  - **The TTL is configurable only per host** (2026-11-08): `FLIGHTDECK_CHECKOUT_IDLE_MINUTES` in
    hostd's environment (default 30 minutes, was 3 days); no `delegate.toml` key sets it.
  - **The high-water pass deletes idle checkouts a user may still want warm** (a big
    DerivedData) when the disk is tight, oldest first. It never deletes a leased slot, so a
    disk filled by a single running build stays full until that run ends.
  - **Submodule caches stay outside retention**, as the item above says: an evicted slot's
    submodule worktrees go with it, but the caches are deleted only by `host prune`.
  - **"Worktree gone" is not detected** on purpose: the host cannot see the controller's
    worktrees, and the TTL covers it.
- **`host ls --disk` sat for minutes on a big, full host — FIXED (2026-10-10).** `Workspace.usage`
  stats every file of every checkout, under the controller's one-hour bulk timeout; on jeeves
  (60 GB of checkouts) it ran for minutes. It now answers within 10 s (ARCHITECTURE.md,
  "Checkout retention"). What stays open:
  - **A figure past the budget is stale or partial, unmarked.** The wire's `WorkspaceUsage` has no
    field to say "last hour's figure" or "still counting", so a reader cannot tell. Adding one is
    a wire change (`DelegationWire.swift`).
  - **The reported `host info` hang was not reproduced.** By the code it cannot last past 10 s:
    `FleetService` answers `host.info` from `HostService.info`, whose `HostLink.request` expires at
    `HostLink.requestTimeout` (10 s); on the host, `HostInfoProbe.gather` reads free space with one
    `statvfs`, which took 0.4 ms on a full tmpfs (`FullDiskTests`, run with `FD_FULL_VOLUME`).
    If `host info` itself hangs again, look at the app's main actor (the reply and the timer both
    land there) or at the CLI's socket, not at the host.

**Controller adapters**
- A replay is recognised when offsets go backwards or a state event arrives, so a `queued`→`started`
  landing just before the replay begins can be taken for its start and leave a hole in the copy
  until the next replay.

**Channel mux**
- The unclaimed-channel cap is skipped once an `accept()` stream exists (controller side only). **FIXED
  (2026-10-08):** the stream buffers at most `maxUnclaimed` channels its consumer has not taken,
  and one past that is closed at both ends. Nothing in the app consumes the stream today, so the
  gap was latent.
- `closedIDs` grows by one tombstone per channel ever closed on a connection; a busy forwarded
  port accumulates them until the link drops. Tombstoning only above a low-water mark would bound it.
  **FIXED (2026-10-08):** `ChannelMux.ClosedIDs` collapses each parity's contiguous run of closed
  ids into a watermark, so only ids closed above the oldest one still open (or never seen) are
  held one by one. The drop rule is unchanged. A single long-lived channel still holds the
  watermark back until it closes.
- Throughput is about one 256 KiB window per round trip per channel (about 5 MiB/s on a 50 ms
  tailnet path). A larger or adaptive window is the lever if bundles or forwards prove slow.

**Sync and results**
- `ResultApplier`'s `.git` check is case-insensitive but does not cover HFS-ignorable Unicode
  variants; git's own `verify_path` does, at checkout. **FIXED (2026-10-08):** `checkSafe` drops
  the code points git's `is_hfs_dotgit` ignores (U+200C–200F, U+202A–202E, U+206A–206F, U+FEFF)
  before the case fold, so `.g\u{200C}it/hooks/…` is refused like `.GIT/hooks/…`.
- A symlink planted *during* an apply makes it throw `unsafe_path` after earlier paths were written,
  and a time-of-check gap remains between the parent walk and the rename (Foundation has no portable
  `openat`/`O_NOFOLLOW` write).
- An apply stages the result inside `.git`, using about the result's size until it finishes.

**Runner**
- A pty run's output ends at the first quiet 100 ms after the leader exits; a later write is cut off
  (Darwin discards unread master output once the slave closes).
- In a Linux container, where PID 1 never reaps, a zombie grandchild counts as dead. A hostd under
  systemd should be unaffected, but that is unverified (see "Unverified live" above).

**Config and routing shims**
- The shim's probe watchdog (`sleep 2`) can linger up to 2 s after the probe returns; `exec sleep`
  would end it with the probe.
- The inline-table deep-key test asserts only that it throws. **FIXED (2026-10-08):** it now
  asserts the exact refusal (`delegate.toml:1: error: expected = after the key`).
- A CLI found on `PATH` (not this build's) costs one extra process start per routed command for the
  `route-exec` probe.
- `recipe add` drops comments inside the recipe's own table when it replaces it, and cannot replace a
  recipe defined only through root-level dotted keys (it throws rather than duplicate it).
- The TOML subset has no multi-line strings, floats or dates; each is a parse error naming its line.
- `delegate.toml` is parsed on the main actor once per tab launch (and per `.flightdeck/` change);
  small files, but a restore of many tabs in one project parses it once per tab.
- Route matching exists twice: the app uses HostKit's `RouteMatcher`, the CLI (which does not link
  HostKit) a copy held to the same answers by `DelegationRouteParityTests`.

**Preflight and port forwarding**
- On a failure after step 4, `release()` returns before the listeners have closed; awaiting
  `released()` (or fixing the comment in `Preflight.run`) would make it exact. `released()` has no
  timeout.
- An established connection with no listener makes the local bind retry for 30 s and then report
  TIME_WAIT, which is the wrong reason.
- The `MemoryPipe` test fake can spin.
- `testForeignTimeWaitIsRetriedUntilItClears` costs about 30 s per run: the kernel's TIME_WAIT.

**App service and CLI**
- After a `slow_reader`, the app keeps the dead `cid`'s subscriber until the run ends (its replies
  are dropped).
- The CLI's 30 reconnects (about 30 s) after a dropped app are a guess at how long a relaunch takes.
- A `long` recipe is known only to the app, so the CLI reads `recipe.ls` first to set `detach`. If
  that read fails while the run succeeds, the CLI waits for a terminal frame that never comes.

**Agent skill and plugin reload**
- **The first launch after this merge sends `/reload-plugins` to every idle adopted claude tab:** a
  missing fingerprint counts as changed. Intended, but expect it.
- The fingerprint is recorded at launch, before any tab is reloaded: a crash before then costs those
  tabs their reload until the next plugin change.
- Deleting the whole `flightdeck-delegate/` directory (sidecar included) reinstalls the skill; the
  permanent opt-out is deleting `SKILL.md` and keeping the sidecar. The skill also survives an app
  uninstall. The maintainer may want a Preferences opt-out.
- `CodexDelegateSkill`'s `CODEX_HOME` environment fallback is dead code (it matches the app's
  convention elsewhere).

**Tests and tooling**
- `scripts/test-unit.sh`'s class check can report a real class as unknown under load
  (`printf … | rg -qx` under `pipefail`: `rg -q` exits on its match and `printf` takes SIGPIPE).
  Suggested fix: `rg -qx "$cls" <<<"$ALL_CLASSES"`. **FIXED (2026-10-08)** with exactly that;
  reproduced first at the real list size (3 false "unknown class" in 2000 checks on one busy CPU).
- `PromptDeliveredLoopbackTests.testPromptTypedFollowsTheAckOverTheWire` is load-flaky (passes alone
  and with the delegation contract reverted).
- **"Listeners are released after any later failure" is checked only against a recording fake**
  (`testEachFailureStopsLaterStepsAndReleasesPorts`), never with real sockets; this is the same gap
  as the `release()`-before-close minor under Preflight.
- `DelegationServiceTests` runs its fake service with real-time replay thresholds
  (`replayIdle: 0.05`, `replayFirstEvent: 0.2`), which can be tight under heavy load, and two
  negative assertions (`testLongRecipeDetaches`, `testAReattachHasNoTimeout`) wait 20–30 ms for
  something not to happen, so under load they pass without proving anything.
- `testRunSurvivesControllerDrop` drops the link with a graceful `link.stop()`, not a half-dead TCP
  connection; the ping timeout path (three missed pings) is covered only by `HostLinkTests`.
- The in-process `DarwinHostServer` in the loopback tests advertises itself over Bonjour as "mini"
  on the LAN for the test's duration, so it can rename-collide with a real host named "mini".
- `test-hostd-linux-interop.sh run|serve` publish `127.0.0.1:47410`, which this Mac's own hostd
  holds while Hosting is on (AGENT-OPERATIONS.md says to turn it off first). The script could check
  the port and refuse with that advice instead of failing later. **FIXED (2026-10-08):** before `docker run`
  it connects to each port the mode publishes and exits 2 if one answers, naming the port and, for
  47410, Settings → Hosting. Before, `docker run` failed with exit 125 and left a Created container
  behind, because the cleanup trap is armed only after it.
- The HostKit `Delegation/*` file headers still say "Implemented by track Cn", which means nothing
  after the merge. **FIXED (2026-10-08):** each now names the type that implements it
  (`Runner`, `ChannelMux`, `DelegateConfigParser`, `Workspace`…); `HostServerCore`'s `send(binary:)`
  note too.

## Hidden tabs and idle polling CPU (2026-10-05)

After the probe fix below, a `sample` of 78 tabs still showed Ghostty's renderer threads at 63.6%
of a core. Of their busy samples, 782 of 855 were in `Metal.surfaceSize()` property reads, ahead
of frames with nothing to draw. libghostty starts every surface focused and visible, and keeps a
display link (a redraw at screen refresh) running for that pair. Upstream turns it off from
`syncFocusToSurfaceTree`, which this app does not have, so every tab restored at launch and never
shown kept its link running. **Fixed:** a surface starts hidden and unfocused, and is marked
hidden and unfocused again whenever it leaves a window (`TerminalPane` detaches every tab but the
selected one). Attaching it and making it first responder turn both back on.

`SessionSleepController.tick` read a pidfile and walked the process tree for every idle tab
every 500ms: ~5% of a core on the main thread. **Fixed:** the cheap policy gates run first, and
the lookups run at most every 5s (`evaluationInterval`). The idle clock is still kept every tick.

Still open: whether smart sleep can ever sleep a claude tab whose agent has MCP-server children.
`hasLiveDescendants` counts them, and that is unverified.

**Later the same day, also fixed:** `TranscriptWatcher` opened every tab's transcript every tick
just to learn it had not grown (~1.5% of a core in `FileHandle` construction alone). It now
skips the tick on a `stat` (`TailReader.hasNothingNew`). And the intake attention badge and
`resumeIfStalled` each re-read `commands.jsonl` per call (~2.6% of a core). That answer is now
memoized on the file's stat and the tape's ack. After all of this, Flight Deck idles at
roughly 5–10% of a core with 78 tabs.

### Not done: event-driven status registry (FSEvents)

**2026-12-23: the scan left the main thread.** Under load it was a large part of what phone
commands waited behind (about 23 of the 81 `WatchClock.fire` samples in a 5s main-thread
sample). It now runs on a per-watcher queue (see ARCHITECTURE.md, "SessionStatusWatcher"), so
the figures below are CPU cost and no longer main-thread time. The merged `applyRegistry` pass
stays on main. FSEvents is still not done, and would now save only wakeups and CPU.

**What it costs today.** The status scan runs on every `WatchClock` beat: 500ms
when the app is active, 2s in the background. Each run lists `~/.claude/sessions/` (57 `.json`
files and 114 entries on 2026-10-05, including leftovers from dead pids), calls
`kill(pid, 0)` for every file, and reads each file's mtime with `resourceValues`. It decodes only
the files whose mtime moved, then hands the whole map to `SessionStore.applyRegistry`. Measured
over 10s with 78 tabs: `drain` 55 samples plus `applyRegistry` 49, about 1.9% of a core on the
main thread. Small, but it is the largest remaining fixed per-tick cost, and it grows with the
number of status files, not the number of tabs.

**What an event-driven version must handle.** These are the facts that shape the design; the
first one rules out the obvious approach:

1. **claude writes status files in place.** Birth time precedes mtime by hours on every live
   file, so updates are not atomic renames. A `DISPATCH_SOURCE_TYPE_VNODE` source on the
   *directory* fires on create, delete and rename only, so it would miss every status change.
   Either use FSEvents with `kFSEventStreamCreateFlagFileEvents` on the directory, or keep one
   vnode source per file (`.write | .extend | .delete | .rename`) and re-arm them as files come
   and go. FSEvents is the simpler of the two. Use a short latency (~0.1s) so a `waiting` edge
   is not delayed: the phone card and the notification both hang off it.
2. **Process death does not touch the file.** A crashed claude leaves its `<pid>.json` behind,
   which is why `drain` calls `kill(pid, 0)` for every file. Events alone would leave a dead
   session showing its last status forever. Pair the watch with `EVFILT_PROC`/`NOTE_EXIT` per
   pid (a `DispatchSource.makeProcessSource`), or keep a slow liveness sweep (every 5–10s).
3. **The tick must not disappear entirely.** `commitStatuses` drives time-based state, not just
   file edges: the stuck-prompt episode and its `answerless` rung at 5s
   (`stuckPromptReportLadder`) and `checkStuckPrompts`' report ladder. Something must still run
   them while any tab is `waiting`. A timer armed only while a `waiting` episode exists is enough.
4. **Accounts multiply the roots.** `startStatusWatching(account:)` starts one watcher per
   claude account home, so it would be one stream per root. Codex status comes from
   elsewhere (`CodexRolloutWatcher`, `CodexNameWatcher`), which is out of scope here.
5. **Keep the full scan as the reconciler.** Have events *schedule* a scan (coalesced, as the
   beat's is) instead of parsing individual events. The mtime cache already makes a no-change
   scan cheap, the existing tests drive `drain()` directly, and FSEvents may drop or coalesce
   events (`kFSEventStreamEventFlagMustScanSubDirs`), which a full drain absorbs.

**Expected win:** most of that ~1.9%, plus fewer main-thread wakeups while idle, which matters
more for energy than for CPU percentage. **Why it was not done:** it touches the status spine
every phone and notification feature depends on, for under 2% of a core. Worth doing alongside
other work in `SessionStatusWatcher`, not on its own.

## Open-prompt probe CPU (2026-10-05)

A tab that claude reported as `waiting` ("permission prompt") had no open call in its transcript.
The last conversational record was plain assistant text, followed by 112 bookkeeping lines, and
the file was last written 53 minutes before the status flipped. Every registry tick widened the
probe to the pager's scan ceiling: the whole 7.1 MB file, twice, every 500ms, on the main actor.
Flight Deck sat at ~112% CPU (`sample`: 92% of main-thread samples under
`PromptService.pushedOpenPrompt`). **Fixed:** the push-side probe caches on the transcript's
`stat` (inode, size, mtime), so an unchanged file costs one `stat` a tick. A widen runs off the
main actor and recommits through `SessionStore.recommitStatuses` when it lands. The answer path
is still uncached.

Still open:
- **Explained: the dialog belonged to a background subagent.** A live screen capture of the same
  tab showed "Bash command · from the implementer agent" ("Dangerous rm operation on
  statically-unresolvable target", which bypass mode still asks about). claude draws a background
  subagent's permission dialog in the parent's TUI and sets the parent `waiting`, but writes the
  `tool_use` to `<conversation>/subagents/agent-<id>.jsonl`. The registry flipped 70ms after the
  subagent wrote the call. "Blocking tool_use is written at raise" still holds, just in another
  file. The 5s `answerless` debounce then made the Mac and phone say "Still working (no response
  needed)" over a real dialog for 90 minutes. **Fixed:** `PromptService` checks the subagent
  transcripts the tab's current claude process has written, and refuses `subagent_prompt` rather
  than `prompt_changed` when one ends on an unresolved call, so `answerless` does not fire and
  claude's own "Waiting for you — permission prompt" stays up. Cost on the live 238-file
  directory: 1.2ms a tick while the tab is in that state.
- **Resolved 2026-10-06 (5af1598a..1412d846, branch `subagent-model`): a subagent's dialog can
  now be answered from the phone.** The plugin registers a record-only `PermissionRequest` hook.
  `DialogAttribution` matches it to the preceding `PreToolUse` with the same `agent_id`,
  `tool_name` and tool input, because claude 2.1.291's subagent `PermissionRequest` carries an
  `agent_id` but no `tool_use_id`. `PromptService` then treats the attributed call, still
  unresolved in that subagent's own file, as the open prompt (`openPromptAgent`). The phone reads
  that agent's page with `timeline.page(agent:)` and answers with `prompt.answer(agent:)`.
  `subagent_prompt` stays as the fallback when no hook attributed the call (older plugin, hook not
  loaded, no match): an unattributed open subagent call still refuses it rather than guessing.
- **The registry poll itself** (`SessionStatusWatcher.drain`, mtime-cached) and the rest of the
  tick were ~4.5% of a core in the same sample. An FSEvents or `DISPATCH_SOURCE_TYPE_VNODE` watch
  on the status directory could replace the 500ms rescan. Not done: it is a separate, smaller win.

- **Resolved 2026-11-02 (branch `subagent-prompt-relaunch`): a subagent's dialog was lost from
  the phone by any relaunch of the app.** "Skills": a background subagent's Bash dialog was raised
  at 23:48:55 and correctly attributed (PreToolUse + PermissionRequest, both with `agent_id`).
  A release swap relaunched the app at 00:01:09, and `HookEventWatcher` started at EOF with the
  attribution only in memory. From then on the tab read `waiting` / "permission prompt" with
  `openPromptCall: null`: `flightdeck prompt` said `no_prompt` and the phone had nothing to show
  or answer. **Fixed:** the watcher persists the pending set (`pending-dialogs.json`) and replays
  the backlog into the attribution at launch, and `PromptService` refuses a restored call whose
  subagent file predates the tab's claude process. See ARCHITECTURE.md, "Dialog attribution".
  `flightdeck prompt`/`answer` had the same gap on their own side: they read the parent's page and
  answered without `agent`, so they said `no_prompt` over a subagent's dialog even once the Mac
  named it. They now read `openPromptAgent`'s page and answer naming it, as the phone does.

Known gaps in the subagent model (2026-10-06):
- `AskUserQuestion` raised by a subagent is out of scope. Only permission dialogs are attributed.
  Checked 2026-11-02 against claude 2.1.316: a subagent is not given the `AskUserQuestion` tool at
  all, so a permission dialog is the only prompt a subagent can raise today. Revisit if that changes.
- A second tab that joins an existing conversation gets no tree replay until the tree changes.
- A subagent dialog already open when Flight Deck relaunches is never attributed: the hook
  watcher starts at the end of the log, so the `PermissionRequest` that raised it is never read.
  That dialog falls back to the `subagent_prompt` refusal.
- Closed 2026-10-06 (final fix wave): a stale attributed dialog outliving an approve-in-terminal,
  an empty tree after the registry briefly lost a tab, every historical agent read while the
  process start was unknown, a tree projected for a tab with no status (drift), the Mac hiding
  a blocked agent's count while the parent waited, and a byte-identical event on every subagent
  file write.
- The phone's Subagents section and card have not been checked on a real device. The GUI check
  (`docs/MOBILE.md`, item 67c) is the maintainer's.
- **Fixed (2026-10-06): `retireEndedDialogs` dropped a fresh attribution.** Two causes: a
  `waitingFor` filling in from nothing counted as a new wait, and a back-to-back dialog lost its
  attribution to its predecessor's waiting-to-busy edge (about 1 in 7 consecutive subagent
  dialogs). A fill-in is no longer a change, and an edge skips a dialog raised within
  `SessionStore.dialogRetireGrace` (1s). Remaining limit: a dialog answered within 1s of
  appearing keeps its attribution until the next edge.
- **Fixed (2026-12-21): a question on the phone was replaced by another dialog, or blinked.**
  - claude reports the end of a wait 1.6 s after the answer (median), and that late edge retired
    the NEXT dialog. A subagent's Bash call was then offered over an open question, and Allow
    chose the question's first option. An edge within `SessionStore.answeredDialogGrace` (5s) of an
    answer now retires nothing, and Allow presses nothing on a question screen
    (`allow-on-question` in the answer log). Remaining limit: about 1 edge in 25 is later than 5s.
  - Records written behind an open question pushed it out of the first read, and the phone was
    told `noPrompt` until the wider read landed. See `PromptService.lastAnswer`.
  - The phone's card kept the last dialog's page and picks until the first tap. They are now kept
    per call (`PromptDrafts`).
- **`@Published subagentTrees` publishes trees that differ only in `SubagentNode.modified`.** This
  invalidates the sidebar up to 2 Hz for each conversation with a writing agent. The cost is not
  measured. Fix: keep the raw tree unpublished, and publish only when the display projection
  changes.

## UI suite on the UI-test Mac (2026-10-06)

`smoke.sh` now runs on the UI-test Mac; see AGENT-OPERATIONS.md §5. The failures
it still reports there, each diagnosed from the run's `.xcresult` screen recording:

- **Both codex tests: the UI-test Mac's environment.** an older codex-cli is below
  `CodexProcessTransport.minimumVersion` (0.142.4), so creating a codex session is refused and the
  tests fail with "creating a codex session added no row". Upgrading codex on the UI-test Mac fixes it.
- **FIXED 2026-10-09 (branch `smoke-macos15`): `testProjectHeadingsReorderByDragging`, "clicking
  a project's chevron did not collapse it".** A product bug on macOS 14/15: the collapse zone was
  the leading 22pt of the `NSTableRowView`, which there starts 10pt left of the cell, so only the
  glyph collapsed and a click in the gap before the name selected the project. The zone is now
  everything left of the name, measured from the cell (`SidebarClickIntent.inChevronZone`).
  Passed on the UI-test Mac (macOS 15.7.2). **Unverified on macOS 26:** the 18pt in-cell width
  comes from the README capture (chevron 6pt and name 18pt inside the cell), not from a run.
- **FIXED 2026-10-09: `testTheWholeShellInOneSession`, "dragging blank row space did not
  reorder either".** A test bug: "40pt right of the title" landed in the terminal pane because
  the title's macOS 15 frame can span the cell. The press is now 65% across the sidebar. The
  title-drag group now presses the title text itself (+28pt), for the same reason: at the
  element's centre it pressed blank space on macOS 15 and passed without testing the text.
- **FIXED 2026-10-09: same test, "the context menu renames a session".** A product bug: Rename
  from the row menu on a row that was not selected selected it, the re-parented terminal took
  focus, and the field's focus loss committed and closed it within one frame. `TerminalPane`
  no longer moves focus to a surface whose session is being renamed. (The "order changing to
  3, 2, 1" in the 10-06 note was the title-drag group's own result, not a late drop.)
- **FIXED 2026-10-09: same test, "typing in the command field updates the controls".** A test
  bug, not the dialog: on the UI-test Mac's narrower Settings window the command wraps, the
  click put the caret before `--verbose`, and the field read `'--brief--verbose'`. The test
  now moves the caret to the end (⌘↓) before typing. The dialog XCUITest reported was macOS's
  "Flight Deck quit unexpectedly." from the libghostty relaunch crash. Every UI class now
  closes that dialog (Ignore) before launching (`dismissFlightDeckCrashReports`). That path has
  not yet run against a real dialog: none was up for the verifying run.
- **FIXED 2026-10-12: "Unable to find hit point for ScrollView" on the command field** — in
  `testPermissionBypassConfirmationUnderChurn` on the UI-test Mac (y≈2600) and in
  `testTheWholeShellInOneSession` on a local macOS 26 run (y≈1225). Not a screen too short for
  the Settings window, as this entry used to say: the window is a fixed 720×560 content (648 pt
  framed) and fits; the field is at the foot of the Agents pane's long form, below its fold.
  XCUITest scrolls an off-screen element's nearest scroll ancestor, and the field is an
  `NSScrollView` itself, so the form never scrolled. The tests now click the hint line under the
  field first (`revealCommandField`, identifier `command-field-hint`), which scrolls the form.

## Cloud infra hosts: account checks (2026-10-07)

- **AWS quota ignores vCPUs already running.** `AWSAccount.quota` compares one machine's vCPUs
  (`describe-instance-types`) with the family's whole Service Quotas value; it does not subtract
  the region's running usage, so `ok` can say yes when the quota is already spent. Usage would
  come from CloudWatch's `AWS/Usage` `ResourceCount` metric for the same quota. GCP does not have
  this gap: `regions describe` carries usage, so its `have` is limit − usage.
- **AWS quota covers only the standard, G/VT and P families.** `AWSAccount.quotaCode` maps
  A/C/D/H/I/M/R/T/Z, G/VT and P (on-demand and spot); any other family (F, Inf, Trn, X, DL,
  mac, u-…) throws `unsupportedInstanceType` rather than guess a quota code.
- **The GCP quota link is not filtered to the metric.** The console's per-metric filter is an
  undocumented `pageState` blob, so `increaseURL` opens the project's quotas page and the user
  searches for the metric (`G2_CPUS`, `NVIDIA_L4_GPUS`…) themselves.

## Cloud infra hosts: tailnet (2026-10-07)

- **The tailnet IP comes from the Tailscale API, matched by hostname.** When several devices
  share a hostname (a previous machine's node not yet gone), `nodeAddress` takes the newest by
  `created`, and `deleteNode` deletes every one tagged `tag:flightdeck-cloud`. `nodeAddress`
  does not filter by tag, so machine hostnames must be unique per machine and never collide
  with one of the user's own devices.

## Cloud interruption notices (2026-11-09)

Built: the Linux hostd (0.2.0) polls EC2/GCE metadata for a spot interruption or preemption,
pushes it as a `hostEvent`, and the controller shows it as `host ls` "reclaiming", `host info`
`interruption`, a `host.changed` tail event and an `infra.json`/`infra ls` mark (ARCHITECTURE.md,
"Interruption notices"). Not done, deliberately or not yet:

- **A running cloud machine keeps the hostd it booted with.** Cloud-init installs the hostd from
  the release this app build pins (`hostd-v<MARKETING_VERSION>`, by digest), once, at first boot.
  Nothing upgrades a live machine: re-running the installer restarts hostd, which cancels its
  runs and services. Machines made before 0.3.2 (hostd 0.1.0) never report a notice; they get it
  only by being replaced.
- **Nothing acts on the notice inside Flight Deck.** `run --on` still sends work to a reclaiming
  host, and the Reaper does not destroy it or mark it gone early; the consumers (testq, an
  autoscaler) read "reclaiming" and act themselves. After the cloud terminates the instance, the
  drift check marks it gone as before.
- **The macOS hostd never polls.** A Mac host is not a cloud spot machine.
- **Never seen against a real notice.** Tested against a fake IMDS on loopback and in the Linux
  container, not on a spot instance that AWS actually interrupted (`aws ec2 send-spot-instance-interruptions`
  via FIS would be the live check).
- **Two macOS HostKit tests fail under load and stop `test-hostkit.sh` before its Linux half.**
  `testSlowHostInfoDoesNotBlockSyncPush` and `testSyncThenRunStreamsOutputAndExitCode` time out
  on a busy Mac. They fail the same way on master without this work, so they are timing, not this
  feature; but while they fail, the script never reaches the Linux container suite, and the
  Linux tests (`InterruptionNoticeTests` among them) have to be run by hand.
- **The orphan risk from the 0.3.3 swap** is under "An app restart mid-apply strands a live
  instance" below: check `flightdeck infra ls --orphans` for `i-0d519ef39c9903988`.

## Cloud infra hosts: as built (2026-10-08)

The [spec's as-built note](superpowers/specs/2026-10-07-cloud-infra-hosts-design.md#15-as-built-2026-10-08)
lists the deliberate departures; this is what is unverified or not built.

**Never run against a real cloud.**
- **The live test has never run.** `FD_INFRA_LIVE=1 ./scripts/test-infra-live.sh aws|gcp` is
  The maintainer's to run, once Settings → Cloud is set up; until it passes, nothing proves the presets,
  cloud-init and enrollment work together on a real machine. Unit suites, `tofu test` on mock
  providers and the Linux container are all this code has seen.
- **The GUI checklist is the maintainer's:** Settings → Cloud and the Set up… sheet (sign-ins, Tailscale
  Connect, budget, the Test button), and the four manual checks at the end of
  [the plan](superpowers/plans/2026-10-07-cloud-infra-hosts.md#manual-checks-nates).
- **Tailscale Connect ran live on 2026-11-10 (tailnet `nateabele.github`).** The token revoked
  itself: Tailscale lists it under Invalidated within seconds. The saved client
  (`kgV5nAsuwd11CNTRL`) exchanges for scopes `devices:core auth_keys`, and both `GET /devices`
  and `GET /keys` return 200 with it. Open items:
  - The earlier hand-made client with the `all` scope is still on Tailscale's Trust
    credentials page. Connect leaves clients it didn't make in place, so delete it by hand.
  - The checklist that Connect now shows until Close (commit d39498827) has render tests and
    unit tests only. Its running state, and a live failure part-way through, haven't been
    seen in the app.
  - Minting an auth key and enrolling a real cloud machine with the new client is still the
    end-to-end check that remains (see the live-cloud items above).
- **GCP SKU descriptions and the price fixture are unverified against a live catalog.**
  `GCPMachineTypes` maps a machine family to the SKU description stem it expects (`N2D AMD
  Instance`, `Nvidia L4`…), and `Fixtures/prices/gcp-skus-compute.json` is constructed, not
  captured (its `prices.provenance.json` entry says so: the recording machine had no GCP
  credentials), so the test proves the matcher against Flight Deck's own reading of the
  descriptions. A stem Google words differently prices nothing, and `up`
  refuses while a cap is set. Probe P4 (three sample types within 1% of the published price) has
  not run.
- **The live per-user AWS pkg install has never run.** The managed `aws` 2.37.10 is installed
  with `installer -target CurrentUserHomeDirectory` and a `customLocation` choice under
  `~/Library/Caches/dev.flightdeck/tools/aws` (the pkg refuses a path with a space). Probe P3 —
  that this works without admin rights on current macOS — is unconfirmed; a user with `aws` v2
  on `PATH` never reaches it.
- **The cloud-final user-manager hardening is unproven on a real image.** cloud-init starts
  `user@<uid>` and exports `XDG_RUNTIME_DIR` before the installer's `systemctl --user`, because
  `enable-linger` returns before the manager is up. That race was reasoned from systemd's
  behaviour and tested only in a container, not on Canonical's Noble image under cloud-final.

**Known gaps.**
- **AWS quota ignores running usage** (detail under "account checks" above): `ok` can say yes
  when the family's vCPU quota is already spent, and the apply then fails with AWS's own error.
- **The disk price is a constant.** AWS prices the boot disk at the US gp3 list price; other
  regions' gp3 rates and GCP's disk SKUs by region are not looked up. Disk is a small share of
  a GPU machine's rate, so the error is cents.
- **The macOS hostd has no idle tracker or keepalive.** Its `idleSince` is always nil (never
  idle, so never idle-reaped) and it has no TCP keepalive or transfer stall deadline. No preset
  creates a Mac, so no cloud machine runs it today; a Mac preset needs both first.
- **The interop gate has no `enroll` mode** (spec §11 planned one). hostd's `enroll` is tested in
  the Linux container's unit suite, against its own admin socket, but no gate drives a Darwin
  controller's real `EnrollmentPayload` through to a hello.
- **`extend` stops at the creation TTL** (spec deviation 6): to run longer, `down` and `up` again
  with a longer `ttl`.

**An app restart mid-apply strands a live instance (open, 2026-11-09).** The 0.3.3 swap at 14:28
quit the app 2 minutes into cloudq2's `tofu apply`, after AWS had launched the spot instance
(`i-0d519ef39c9903988`, profile radify) but before the apply returned outputs. `infra.json` kept the
machine as `provisioning`, and `resumeAfterLaunch` handles an unexpired `provisioning` machine
whose instance still exists by doing nothing (`InfraService`, the `.planned, .provisioning` case):
it never reads the outputs, sets no endpoint and never moves it to `enrolling`, so the machine
cannot come online and bills until the Reaper's TTL. Fix: on resume, re-read the outputs from the
state (`tofu output`, no apply) and continue at `enrolling` when the instance is there. Also
unknown: whether provenance recorded the instance (it is recorded after an apply, and that apply
was killed); if not, `infra down` refuses to delete it. Until fixed, a swap must wait for every
apply (AGENT-OPERATIONS rule from the Quarry queue coordinator: no `tofu`/`terraform` child of the
app, autoscaler not mid-`UP`).

**`host info` reports a hard-coded hostd version (open, 2026-11-09).** `hostdVersion` is a wire
constant, not the release version: `"0.2.0"` in `HostDaemonLinux/LinuxHostd.swift` and `"0.1.0"`
(`darwinHostdVersion`) in `HostDaemon/DarwinHostServer.swift`. No release bumps it, so every host
misreports: cloudq2 ran the hostd-v0.3.3 release and showed `0.2.0`, and the Quarry queue's watchers,
which keyed on that string, fired falsely. Support for a feature is only provable with a real run
(a pre-0.3.3 hostd refuses `--include-repo` with `include_repo_unsupported`). Fix: derive the string
from the build version (the `hostd-vX.Y.Z` tag or `MARKETING_VERSION`, passed in by
`build-hostd-linux.sh` and the Xcode build), or have the release script bump both constants; keep a
separate wire/protocol number if peers need one. Consider also listing capabilities in `host info`.

**`on_online` (2026-11-09): what is unverified or left.**
- **Never run against a real machine or a real app.** The hook is tested through a fake spawner, the
  real spawner against a shell script, and `InfraService` with fakes; nobody has watched a hook
  `flightdeck run --on "$FLIGHTDECK_HOST"` against a live cloud machine from a packaged build. That needs
  `test-infra-live.sh` and the installed app, which are the maintainer's.
- **A hook that ignores SIGTERM survives a quit.** `down` and the Reaper SIGKILL the group 10 s after
  the SIGTERM, but the app's `willTerminate` handler cannot wait that long, so a quit sends only the
  SIGTERM and the delayed SIGKILL dies with the process. The next launch shows the run as
  `interrupted` and does not run it again.
- **The log goes with the machine.** `infra/<name>/on-online.log` is in the work directory `down`
  deletes, so a failure notification's log path stops existing once the machine is destroyed. The
  record is gone then too; copy the log out first if it matters.
- **No `recipe check` of the command itself**, by design (it is the user's), and the key is not
  honoured for hand-paired hosts, `exec`-style one-offs or the Settings test machine.
- **Control socket path.** The hook's environment carries `FLIGHT_DECK_CONTROL_SOCKET` for this build
  (a Debug app's socket is not the default one), so it needs a state directory short enough for a Unix
  socket, as a tab does.

**Not built** (spec §13): Mac instances, SkyPilot, Packer images, remote OpenTofu state, and
native cloud budgets (AWS Budgets / GCP Budgets) as a backstop to Flight Deck's own caps.

## Grok as a planning harness (2026-10-07, Track G)

- **Data use.** xAI's consumer plans may use prompts to train its models. Check xAI's data
  settings before you use a Grok agent on a private repo. The Rounds editor shows the same note
  whenever Grok is offered.
- **Rate-limit spellings are unverified.** grok's usage-limit messages come from its 1.0.30
  string table. No live run has produced one. The first real weekly-limit failure must be
  captured as a fixture.
- **Isolation is `HOME`, not flags.** grok finds Claude Code plugins under `~/.claude/plugins`,
  and no compat switch covers that path. `GrokProfile.environment` sets `HOME` to the grok home.
  If a grok update reads plugins from another path, a seat inherits hooks again. To check, read
  `grok inspect --json` under the seat environment.
- **Project hooks.** A project the operator has trusted in grok still runs its own
  `.grok/config.toml` hooks and MCP servers. This is the same behaviour as when the operator
  runs grok there.
- **Accounts.** `GrokProfile.environment` binds `GROK_HOME` (and `HOME`) for an account. A grok
  seat bills the project's grok assignment like every seat (unify brief R9); with no grok account
  record it runs in the built-in home.
- **Model ids drift.** The aliases (`grok-4.7`, …) are fallbacks only. Detection reads
  `grok models` at launch, on "Check again", and on app activation while an agent is signed out.

## Gemini as a planning harness (2026-10-07, Track M)

- **Read-only is an FD-owned agy project (2026-10-15, agy 1.3.6).** agy's default permission mode
  auto-denies every write in a headless run, but since 1.3.6 it also auto-denies every shell
  command (`ls` included) and every `view_file` outside the workspace, and a denied tool ends the
  turn with no answer — the "failed" Gemini seats read a repository's neighbour with `ls` or
  `read_file`. `GeminiPlanningProject` writes `~/.gemini/config/projects/flight-deck-planning.json`
  (additive, rewritten when it differs, before every read-only seat) and `--project` selects it:
  allow `read_file(/)` and the reading commands, deny every writer by name (an explicit deny is an
  error the seat reads; an unlisted command ends its turn). Deny beats allow wherever the allow
  comes from, so an operator's own `write_file(...)` allow in `~/.gemini/antigravity-cli/settings.json`
  cannot make a seat write. `--sandbox` is no longer passed: on 1.3.6 it hides directories outside
  the project from the shell and is no write boundary (`sed -i` ran under it). Probed live: reads
  and a sibling repository's `ls` succeed; `write_to_file`, `touch`, `rm`, `sed -i`, a redirect
  and `python3` are refused, including an unsandboxed retry. Not covered: `git -C` (no rule can
  match it; the seat's note says to run git from inside the repository) and `rg --pre` /
  `git diff --output=` style writes, which no rule can tell apart. Settings in a workspace's
  `.agents/` are ignored by agy, and a HOME override signs it out, so the project file is the only
  non-invasive place.
- **Lost answers cost a resume.** agy ENDS a turn on any tool it auto-denies, with no answer.
  The one schema-repair resume (`AgentProfile.answerlessTurnMarker`) recovers it. The first
  four-family live round needed 1 such resume for its 1 Gemini seat. Expect about one per seat.
  If the second turn also ends without an answer, the seat fails as `invalidOutput`.
- **Rate-limit spellings are unverified.** `RESOURCE_EXHAUSTED`, quota, 429 and "too many
  requests" come from Google's API docs. No live run has produced one. Capture the first real
  one as a fixture.
- **Data use.** Google's consumer plans may use prompts to improve its models. Check Google's data
  settings before you use a Gemini agent on a private repo. The Rounds editor shows the same note
  whenever Gemini is offered.

## Four-family planning rounds (2026-10-07, branch `planning-4way`)

- **The Grok reviewer is the slow seat.** In the first four-family live round it took 745 s at
  medium effort. Its previous run at high took 763 s. The next-slowest seat was the claude
  integrator at 406 s. Medium cut Grok's input tokens from 337k to 118k but barely changed the
  time: the time is the model's reasoning. If rounds stay slow, the next levers are `low`
  effort for the Grok reviewer, or `grok-4.7-build-fast`. Neither has been measured.
- **Grok proposes many changes.** In that round Grok proposed 38 changes and Gemini proposed 4.
  All 4 of Gemini's matched one of Grok's, so the coverage band read "saturated". That one round
  is not enough to judge Grok's precision. The integrator then spent 406 s applying them.
- **Gemini resume token counts look cumulative.** The resumed Gemini turn reported 162k in and
  45k out for a one-sentence answer. agy's `usage` on a `--conversation` turn appears to cover
  the whole conversation. Check before reading Gemini token counts as per turn.
- **No XCUITest drives the Rounds editor.** It is covered by `RoundConfigEditorTests` and by the
  offscreen renders in `RoundConfigEditorRenderTests` (`FD_ROUNDS_RENDER_DIR`), which include a
  four-family case. A UI test needs an intake fixture and an availability seam (spec §5).
  The shaping-time editor (pause, change the reviewer, Save) is covered the same way:
  `IntakeServiceRoundEditTests`, `ShapingEditTests` and `RoundsEditPausedRenderTests`
  (`FD_ROUNDS_PAUSED_RENDER_DIR`). Its UI test also needs Grok offered on the UI-test Mac, which
  depends on that machine's installed and signed-in CLIs.
- **Gemini accounts.** agy has no home variable, and its login is in the per-user keyring. A
  Gemini seat always uses the built-in account, and the editor offers no Gemini accounts.
- **The Flight Control UI tests fail on the UI-test Mac: diagnosed, not an app regression.**
  On 2026-10-07 `RoutingUITests` (all 6) and `CapacityUITests` failed with their gates set, on
  master `2e922a11` and on `planning-4way` alike, with "the Flight Control tab did not open".
  - *Cause:* the run's recordings show a Little Snitch connection alert ("Flight Deck wants to
    connect to api.anthropic.com", badged TERMINATED) over the Settings toolbar. The Flight
    Control tab button sits under it, so every click hit the alert and Settings stayed on Agents
    (the hierarchy dumps agree). Little Snitch's own log on the UI-test Mac puts the alert up at
    18:11:10, two seconds after that day's first gated run started its runner, and it was still
    up hours later. The routing-redesign pass (6/6, 2026-10-06 16:53) ran while no alert was up.
    Which process inside the app made the connection is unconfirmed: Little Snitch's traffic
    log needs root. The likeliest is the seed session's real `claude`.
  - *Fixed in the tests:* the Flight Control classes open the tab through `openFlightControlTab`,
    and click tabs and sections through `clickUnlessCovered`. That refuses to click under a
    Little Snitch, system-alert or SecurityAgent window and fails naming it, with a full-screen
    screenshot. A click on such an alert could answer it.
  - *Fixed in `smoke-remote.sh`:* it prints the passed/failed/skipped counts. A named selection
    whose every case skipped ends `SMOKE SKIPPED` (exit 5), not `SMOKE PASS`.
  - *Still open, needs a person at the UI-test Mac:* dismiss the alert, and add a Little Snitch
    rule so the Debug build's agents can reach api.anthropic.com without asking. Also keep the
    screen unlocked during runs. The re-run after the fix (2026-10-07 18:37) found the display
    asleep and failed all 6 at launch with "Failed to activate application … Running
    Background", so `RoutingUITests`, `CapacityUITests`, `CapabilityIndexUITests` and
    `SwarmUITests` have no green run on master yet. Run each once, with its script
    (`test-routing-ui.sh`, `test-ui-capacity.sh`, `test-ui-capability-index.sh`,
    `test-ui-flight-control.sh`), once the alert is gone.

## Planning bills the project's accounts (2026-10-08, unify Track P)

- **A pool with nothing leasable runs unleased.** RESOLVED at integration (2026-10-08):
  planning now resolves through the tabs' `AccountResolver`, so it follows the tab rules (every
  member over soft → the first over-soft member, no notice; every member over hard → the one with
  the most headroom, and the runner start or triage turn posts the same "Every account in … is
  over its limit" banner a tab posts).
- **Fallback seats are not shown billing.** The Rounds editor's "Bills:" line names the seat's
  primary agent only; a fallback to another agent bills that agent's assignment, unshown.
- **The ledger re-adopts leases only on the first tick after relaunch.** Between launch and that
  tick, a local pool could hand a live runner's slot to someone else. No live user of local pools
  in planning today.
- **Only claude seats meter usage.** RESOLVED (round 2, accounts-leases): codex seats read their
  rollout's `rate_limits`, grok seats their home's billing line, gemini seats poll agy `/usage`
  while running, and any non-claude seat stopped by its limit refuses its account. What stays
  open: a grok seat's reading is only as fresh as that account's last TUI turn (headless grok
  logs no billing line), and none of the three has been seen against a live planning run.

## Unify agents, grok/gemini tabs, account pools (2026-10-08, integration)

Merged from `unify-grok`, `unify-gemini`, `unify-accounts` and `unify-planning`. The unit suite
and the phone unit bundle are green; everything below is what no automated run has seen.

- **No UI test ran.** The UI-test Mac's screen was locked (`CGSSessionScreenIsLocked`), and
  `CapacityUITests` failed at launch with "Failed to activate application … Running
  Background" before any of its steps. `CapacityUITests` was changed by this work (add-pool now
  goes Capacity → "Edit Pools in Accounts…" → Accounts → "Add Pool…") and has never passed in
  that shape. Unlock the UI-test Mac, then run each once: `test-ui-capacity.sh`,
  `test-routing-ui.sh`, `test-ui-capability-index.sh`, `test-ui-flight-control.sh`. The Little
  Snitch alert in the entry above may still be up.
- **GUI checks for a person (none can run here):**
  - *grok tab:* the composer gate; the Ctrl+S stash round trip around a phone prompt; digit
    answers and Ctrl+C under Ghostty's kitty keyboard mode; the phone permission and question
    cards; the status glyphs (from `events.jsonl` + `active_sessions.json`); `/rename`.
  - *gemini (`agy`) tab:* launch, the `.rebound` re-pin after the first submit, the status
    glyphs, a phone answer, Ctrl-U/Ctrl-Y under kitty keyboard mode, and a narrow terminal.
    Whether `agy --conversation=<id>` holds its presence lock before the next submit is
    unverified, so a resumed gemini tab may read not-live until then.
  - *Accounts tab:* drag and drop (reorder, into and out of a pool, the cross-agent refusal) and
    the pool popover's anchor. The row model is unit-tested; the gestures are not.
  - *Projects and Agents panes:* `FlagRow`'s pickers are now trailing-aligned (one input column
    with the account pickers). Rendered for Projects only; glance at Settings → Agents too.
  - *Planning on a spent pool:* the banner is a user notification keyed by the intake id;
    clicking it activates the app and selects nothing.
- ~~**The phone shows no gemini permission card.**~~ Fixed 2026-10-09 (round 2,
  `gemini-phone-prompt`): the Mac sends its derivation as `WireSession.openPrompt` for any
  reader with `transcriptCarriesOpenPrompt == false`. See ARCHITECTURE.md, "A gemini dialog
  reaches the phone in words". Still unverified: a real agy dialog answered from a real phone
  (Allow, and Deny on the last row), and a supersede with a real agy (approve in the terminal,
  next dialog raised) clearing the old card on the phone.
- **grok has no hook, so no turn recovery and no hard rejection.** Rate-limit and final-failure
  signals reach grok only through a `StopFailure` hook in the user's `$GROK_HOME/hooks/`, which
  Flight Deck does not install. Claude Code plugin hooks still load inside grok tabs, because the
  tab's shell keeps the real `HOME`.
- **⌘K live indexing for grok and gemini (fixed 2026-10-09, `gemini-live-index`).** Both tabs
  now ingest new prompts and replies on the watch beat, like claude and codex, instead of waiting
  for the next backfill. Unit-tested on synthetic lines only. The live write timing is probed:
  agy 1.3.1 wrote the request to `transcript_full.jsonl` ~30 ms after submit, and the reply at
  turn end. Not seen in the real app: a gemini tab's first request after the `.rebound` showing
  up in ⌘K, and a grok tab's live rows. A gemini tail starts at byte 0, not at the end. This
  re-reads a resumed conversation's history once per attach. It is deduplicated, but it costs a
  full read of each restored gemini tab's transcript at launch (tens of KB each today).
- **`ProjectViewInspectorLiveTests.testInspectorClosesFromTheEditorAndIsRememberedPerProject`
  failed on master `587fb3f7` (resolved 2026-10-09, `inspector-test-fix`).** It failed at line 58
  ("the panel itself collapsed") because every display was asleep, not because of a code change.
  With all displays asleep, AppKit never finishes the column's open animation, and `.inspector`
  then drops every later `false`. A close sent 3 s after the open was dropped too. The same code
  fails back to `61e58016`, the commit that added the test. Measured: 3 of 3 passes with the
  displays awake, and a failure on every run with them asleep. The test now skips when every
  online display is asleep. It is not loosened: a skipped run says nothing about the close race,
  so judge that test only from a run with an awake display. A suite run with the displays asleep
  (an unattended run overnight) skips it and does not guard it. Not a product bug: nobody can
  press ⌥⌘I at a dark screen.
- ~~**No model picker for grok or gemini tabs.**~~ Fixed 2026-10-09 (`tab-model-pickers`):
  Settings → Agents and → Projects have a model pane for each; see the entry below.
- **`FlywheelProgram` names: VERIFIED 2026-10-09** (am 0.3.35, grok 1.0.30, agy 1.3.2).
  `--program` is free text: `am` stores and lists it but never validates it, and neither the
  pre-commit guard nor file reservations read it. `grok` and `agy` are what ntm itself registers
  (`agentTypeToProgram` passes both through), and `agy` is in Agent Mail's known-program list as
  Antigravity. Live, in a scratch repo with isolated Agent Mail storage, Flight Deck's exact
  setup and `am macros start-session` flow booted a grok and an agy identity next to claude and
  codex ones; all four sent and received mail; the guard blocked each non-holder's commit to a
  reserved file and let the holder's through, for grok and agy holders alike; and real headless
  `grok -p` and `agy -p` runs sent mail under the injected `AGENT_NAME`. Only consequence of the
  names: ATC's liveness prior (live only under `am serve-http`) files both as "unknown" (300s
  silence before suspicion, against 60s for claude-code and 120s for codex-cli), the same as for
  ntm's agents. Still unseen: a grok or gemini *tab* in a real Flight Control swarm in the app.
- **Every agent is tab-ready.** The R4 gate stays (`AgentID.tabReady`) for the next agent; its
  tests use the task-local seam `AgentID.$tabReadyOverride` to stand one agent in as not ready.

## grok and gemini tab model pickers (2026-10-09, `tab-model-pickers`)

Settings → Agents and → Projects now edit grok's model and effort and gemini's model and
`--mode` (`TabModelOptionsForm`), merged field by field per project and applied at launch and
resume. What is still open:

- **No GUI run.** The panes are unit-tested and rendered offscreen only. `TerminalSmokeTests`
  gained the activity "the grok and gemini rows open their own model panes"; it has not run.
  Check by hand: pick a grok model and effort, open a grok tab, and read its footer
  (`Grok 4.7 Fast (low)`); set gemini's mode to plan and read agy's footer (`plan ·`).
- **grok has no mode picker.** grok 1.0.30's TUI accepts `--permission-mode plan`, but a probe
  (2026-10-09) still raised the ordinary Edit permission card for a write, so its effect on a
  tab is unproven, and `GrokDialogDriver` is built on the default mode's cards. Re-probe on a
  later grok before adding it to `GrokOptions`.
- **Routing still lists models its own way.** `GrokRoutingCapabilities.modelCatalog` offers the
  profile's static aliases, and `GeminiRoutingCapabilities` runs its own `agy models`. Settings
  reads planning's detection instead. They agree on the ids today; folding routing onto
  `IntakeService.detectedModels` would make it one probe.
- **Another load flake.** `PlanReadingPositionTests.testBreadcrumbNamesTheSectionScrolledUnderThePinnedBlock`
  failed once in this track's full run (`PlanFoldingTests.swift:258`) and passed when run alone, as
  did `PlanningRenderTests.testASeatBeatRedrawsTheLiveCardAlone` (listed above).
- **A resumed tab takes today's settings.** As for claude and codex, a resume re-resolves the
  project's options, so changing the model in Settings moves an existing grok or gemini tab to
  the new model at its next resume.

## Tab leases follow the agent; every seat meters (2026-10-09, round 2 accounts-leases)

- **Restored tabs re-lease and leases follow the agent process.** RESOLVED: `SessionStore
  .reconcileTabLeases` (every 5 s) releases a tab's lease 30 s after its agent process is gone
  and re-takes it on the tab's own account when the agent runs again, which also covers a tab
  restored after a relaunch. Unverified live: the probe was tested on real child processes
  (argv[0], SIGSTOP), not on a real Flight Deck tab under fd-abduco. A GUI check: open a tab in a
  project assigned a pool, quit the agent (`/exit`), and watch the pool's lease count in Flight
  Control drop within ~35 s; run the agent again and watch it return.
- **A dropdown-chosen account inside the project's pool now leases once its agent runs.** Before,
  an explicit dropdown choice skipped leasing entirely; the sweep counts any running tab whose
  account the project's pool lists. Intended (the lease counts running agents per account), noted
  because it changes what the pool meter shows.
- **The lease sweep walks the process tree.** Only for tabs in a pool-assigned project or holding
  a lease, every 5 s. Not measured on a large fleet.
- **The index refresh takes no lease today.** RESOLVED (round 2, index-refresh-pool): the index has
  its own assignment (`CapacityPreferences.indexAccount`, an account-or-pool picker under Refresh
  agent on the Capability Index pane). Unset is claude's pool — the one user claude pool if there
  is exactly one, else `claude-default` — leased for the refresh and released on success, failure
  and cancel (new Stop button). Each source's `rate_limit_event`s meter the leased account.
  Claude only: every source runs `claude -p`. Unverified live: no real refresh was run (it spends
  tokens), and the picker and Stop button have not been clicked in the app. GUI check for the maintainer:
  with a claude pool, open Settings → Flight Control → Capability Index, see "Default (<pool>
  pool)" under Refresh agent, press Refresh now and watch the pool's lease count in Flight Control
  rise by one, then press Stop and watch it drop.
- **A refresh's lease is not re-adopted after a relaunch.** Quitting mid-refresh kills the run (it
  is in-process, unlike a planning runner), and the ledger is in memory, so nothing leaks; noted
  only because planning re-adopts and the index does not need to.
- **Codex seat rollouts are found by start date.** `CodexRolloutFile` lists the seat's local start
  day and its neighbours under `$CODEX_HOME/sessions`. A codex that ever files rollouts by another
  scheme would silently stop metering seats.

## Smart sleep moves the lease; a spent account moves the conversation (2026-10-09, round 2 sleep-lease-rollover)

Replaces round 2 accounts-leases' ruling that a SIGSTOP'd agent keeps its lease (the maintainer rejected it).
Freeze releases the lease; thaw re-leases the same account; a spent account rolls an idle
conversation onto another pool member in the same tab. See ARCHITECTURE.md, "One resolver turns
an assignment into a login".

- **Never run in the app.** Every path is unit-tested (`SleepLeaseRolloverTests`,
  `ConversationTransferTests`, `ComposerDraftTests`), and the per-CLI transfer was probed by hand,
  but no real tab has frozen, thawed and rolled over. GUI check for the maintainer: put a project on a two-
  account claude pool, let a tab smart-sleep with half a sentence in its composer (pool count drops
  by one at once), push the first account over hard (or wait for a real limit), select the tab:
  it should resume the same conversation on the second account with the half sentence back in the
  box, unsent, and a notification saying it moved.
- **codex and grok resume under a second home with full model context is unverified.** Only one
  codex and one grok login exist here, and copying credentials to fake a second risks rotating the
  real refresh token. What was proven (2026-10-09): codex-cli 0.160.0 `exec resume` and the
  app-server's `thread/read` find a rollout copied into a home whose state database never saw the
  thread; grok 1.0.30 `grok export <id>` finds a copied session directory by id under a new
  `GROK_HOME` (the `-r` path stops at "Not signed in" in an empty home). claude 2.1.295 was
  proven end to end across two real signed-in homes (the copy answered a codeword from the first
  home's turn). OpenCode 1.18.34 export/import was proven against a running server on the second
  data root, but not resumed with a model.
- **Fixed 2026-11-02: the old home kept a stale copy.** Moves now finish with `retireSource`, so
  one copy remains. Duplicates that older builds left are not deleted. Search hides the older
  twin, and resume uses the newer one (`SearchIndex.currentTranscript`). Two ways a duplicate can
  still appear: a tab closed while its rollover copy ran leaves the staged copy, and a
  `retireSource` that fails (with a notice) leaves the source. codex's state database in the old
  home keeps a row for a moved thread, because Flight Deck does not edit that database. An
  OpenCode rollover loses rows written between its export and the old agent's exit; the agent is
  idle by then, so there are normally none.
- **The codex and OpenCode rollover path is not unit-tested through the store.** It needs a real
  app-server or `opencode serve`; the transfer itself is tested, and the store path reuses
  `preparedAdapter`/`rebind` as a reopen does.
- **claude's placeholder is recognised by shape.** `ClaudeTextChannel.draft` reads `Try "…"` and the
  queued-messages hint as empty. A real draft of exactly that shape is lost on a rollover; a hint
  of a new shape is pasted into the resumed composer as if typed (never submitted).
- **A carried draft gains spaces for wrapped rows.** claude, agy and OpenCode word-wrap their
  composer and the screen cannot tell a wrap from a typed newline, so wrapped rows are joined with
  a space.
- **Thaw-time notices only.** A tab whose account goes spent while it is awake is not moved; only a
  thaw re-decides. A swarm agent is never rolled by a thaw (the hand-off driver owns its account),
  and its swarm lease is not released at freeze.
- **The resumed claude tab may raise the folder-trust dialog** if the new account has never
  trusted the project directory (each `CLAUDE_CONFIG_DIR` keeps its own `.claude.json`). The draft
  waits for the composer (up to two minutes) and is dropped after.

## grok phone answers: sets, checkboxes, typed, subagent cards (2026-10-09, round 2)

Question sets, multi-select and typed answers now drive grok from the phone, and a subagent's
permission card is offered as the child's own call. Evidence: `.superpowers/grok-tui-facts-2.md`
(grok 1.0.30, probed in a pty that answered grok's kitty query; grok pushed flags 3).

- **No Ghostty surface has run any of it.** The probe emulated Ghostty's byte encoding under kitty
  flags 3; the unit tests drive a modelled card (`GrokQuestionCardSim`). GUI check for the maintainer, in a
  real grok tab: from the phone answer (a) a three-question set mixing a radio, two checkboxes and
  a typed answer, (b) a lone checkbox question with two boxes, (c) a typed answer, (d) a background
  and a foreground subagent's write card. On a stall, read `~/Library/Logs/flight-deck-answer.log`
  first: a `check=keyed-screen-mismatch` record carries the screen the step refused.
- **Space is a new key event** (`sendCharacterKey(" ")` → Ghostty's `space` key with text " ").
  Never sent on a real surface by any test.
- **Not probed, so not offered or not claimed:** a subagent's QUESTION card (the reader offers only a
  child's permission); two cards at once (refused as ambiguous); Return on the free-text row of a
  LAST multi-select question (driven as on the other questions; the user guide says it submits);
  more than nine options (keys `a`–`f`, user guide only); a very long typed answer (the editor
  check accepts a shown prefix).
- **A background subagent's card while the parent runs some OTHER tool** is refused (no card):
  the parent's own open call is then not a subagent wait, and which card is up cannot be read.
- ~~**The question deny is still Ctrl+C**, which cancels the turn.~~ Fixed 2026-10-09 (round 2
  `grok-dismiss`): Deny on a grok QUESTION is Shift+x ("dismiss, the agent continues"), read-guarded
  (`AgentQuestionDismisser`, `SessionStore.performDismiss`): Tab first on a parked card, nothing
  into an open editor, a card still up after the press filed as `keyed-screen-mismatch`. The phone's
  blind Abort dismisses a question card too. Probed on grok 1.0.30 under a pty emulating Ghostty's
  kitty encoding, not on a real Ghostty surface: the uppercase-letter key event (`sendCharacterKey("X")`,
  Shift consumed) was traced through `key_encode.zig` to send plain `X`, never run on a surface.
- **A grok PERMISSION deny still cancels the turn.** Ctrl+C and the card's own "No, reject" digit
  both end it (`turn_ended cancelled`, `permission_rejected`, probed). The one non-cancelling refusal
  is "No, reject" WITH typed feedback (`↓` to the row, type, Return: `permission_resolved
  decision:"followup"`, the text becomes a user message, the turn goes on). The phone has no
  deny-with-a-message, so this is not wired.
- **grok's composer CAN draw a placeholder** (`│ ❯ Build anything`), seen once on 1.0.30 after a Tab
  sent with the keyboard parked in the scrollback and no card up. `GrokScreen.composer` would read
  it as a draft, and `GrokTextChannel` would stash it with Ctrl+S before typing. Not reproduced
  or handled.

## OpenCode adapter and planning harness (2026-10-09, round 2 opencode)

Ported from the unmerged 2026-10-04 `opencode-adapter` worktree onto the unified agent model and
merged. `.opencode` is tab-ready and headless-ready. Verified by the unit suite and by
`scripts/test-opencode-live.sh` (a real `opencode` 1.18.34 with a scripted model, tabs and
planning seats). What remains:

- **Never run in the GUI.** The New Session entry, `opencode attach` inside a Ghostty tab, the
  phone's timeline and answer cards for an OpenCode tab, `OpenCodeOptionsForm`, and an OpenCode
  seat in the Rounds editor are unverified end to end. The screen grammar came from pyte captures,
  not `ghostty_surface_read_text`; a difference would show first as `hasComposerBox` refusing.
- **Never run against a real model.** Every live run used the fake model. A real provider's turn
  (and whether a real model reliably returns bare JSON from the prompt-borne schema) is unverified.
- **No account is seeded for an existing install** (the rule grok and gemini follow): OpenCode tabs
  run in `~/.local/share` until the person adds or scans for an account. A fresh install seeds it.
- **Older builds and the shared files — mitigated, not free.** The side keys
  (`AgentForwardCompatibility`) keep a pre-unify build from resetting everything, but a build that
  SAVES drops them, so after a rollback the moved tabs and settings are gone. grok and gemini are
  moved aside too (they are outside `readableByEveryBuild`), so the installed unify Release, if
  swapped back in, shows no grok/gemini tabs and re-adds their agent rows with empty options.
- **`XDG_DATA_HOME` in a non-default account's tab** is seen by every XDG-aware tool in that shell.
- **A switched session is not followed.** `/new` or `/sessions` in an attached TUI moves it to
  another session while the tab stays pinned; nothing re-pins it (codex has `CodexPinReconciler`).
  `resetContext` is unsupported for the same reason.
- **No hand-off exit and no usage meter.** `exitCommand` is nil (the text channel is
  `prompt_async`, where `/exit` is a message to the model); OpenCode reports no quota.
- **A TUI attached after a request was raised does not draw it**; a server restart loses the
  in-flight turn, queue and pending requests; an abort before the model's first chunk is a plain
  `session.idle`; OpenCode's bash tool sometimes reports `(no output)` (all measured on 1.18.34).
- **The mirror never shrinks** (an OpenCode undo leaves the message in the mirror).
- **The planning default model is `opencode models`' first line**, not the person's configured
  default — `opencode models` does not mark one.
- **The integrator's edit pattern assumes OpenCode's worktree is the nearest `.git` ancestor**
  (else `/`). Probed for both; a linked-worktree `.git` FILE is treated the same, unprobed.

## Re-checking planning agents without a relaunch (2026-10-09, round 2 recheck-agents)

Planning's agent detection ran once per launch, so an agent signed in afterwards (`grok login`)
stayed unavailable in the Rounds editor and the tab model pickers until a relaunch. Fixed: the
editor has "Check again" under its sign-in notes, and the app re-checks on becoming active while
an agent is signed out (at most once a minute). What remains:

- **The login-shell PATH is not re-read.** A re-check reuses the PATH `LoginShellPath` resolved
  once per run. A CLI installed into a directory already on that PATH is found; one installed
  into a NEW PATH directory still needs a relaunch (rounds spawn with the same cached PATH, so
  offering it would fail at round time anyway).
- **No button for a CLI that is merely not installed.** "Check again" shows only beside a note the
  editor draws (signed out, or a check that failed or timed out); "not installed" has no note.
  Installing a CLI mid-session is picked up by the next press made for another reason, or a relaunch.
- **Routing is not refreshed.** `GrokRoutingCapabilities`/`GeminiRoutingCapabilities` keep their
  own lists (see "Routing still lists models its own way" above), so a re-check does not reach them.
- **GUI-unverified.** Rendered offscreen only; pressing it against a real `grok login` is the maintainer's.

## Inspector modes and agent stacks (2026-10-09, `inspector-modes`)

The planning inspector's Notes/Rounds modes and the per-round agent stacks shipped
(ARCHITECTURE.md, "The inspector has two explicit modes"). What remains:

- **GUI-unverified.** Pinned by unit tests (`DetailLayoutTests`, `AgentStackModelTests`,
  `IntakeServiceSelectionTests`) and the offscreen `ProjectViewInspectorLiveTests` (the segmented
  control exists and stays on Rounds with the plan focused). Not yet seen in the running app:
  ⌥⌘1/⌥⌘2 and View ▸ Inspector, the click from a round's stack scrolling the inspector to its
  section, the agent drill-in's back button, and VoiceOver on the segments and the card's
  "Show Agents in Inspector" action.
- **The departures board's slots carry no stack** (nor, since `rounds-timeline-editor`, a chip). The split-flap tape has no room in a slot, and
  its hover card was left alone; the cards under it and the live round's header carry the stacks.
- **A chip's click is a nested button inside a tappable card**, never clicked by hand. SwiftUI
  normally gives a nested `Button` the click; if the card's tap gesture wins instead, the chip
  opens the round's detail panel rather than the inspector.
- **A synthesis round's stack includes the integrator**, whose editor row lives under Refine;
  the Synthesis stage says so in a note rather than repeating the row.

### The menu bar blinked on every mode or tab switch (fixed 2026-10-09, `inspector-mode-flicker`)

The maintainer, on the Release from `4e13c49d`: the Tools menu vanished and came back, and much of the
window redrew on a lag, on each Notes/Rounds switch and each switch between a plan and another
tab. Two causes, both from `4e13c49d`, both fixed:
- View ▸ Inspector was a SwiftUI `Commands` reading a focused value that carried the mode and
  existed only while a plan was on screen. Any change in a `Commands` body's output makes SwiftUI
  reconcile the main menu, which prunes the AppKit Tools menu until `ToolsMenuController` heals
  it. Measured in a standalone SwiftUI app with a Tools menu inserted the same way: 10 prunes in
  10 mode switches and 10 in 10 plan/terminal switches (macOS 15 focused value; macOS 26
  observed object, same 1:1). Now AppKit items (`InspectorMenuController`): 0 in 10.
- The mode was a `@Published` on `IntakeService`, which `SessionStore` forwards: each switch
  re-evaluated root 1, project 1, detail 2, live card 2 (`ProjectViewInspectorLiveTests`). Now
  `InspectorModeStore`, observed by the column alone: 0, 0, 0, 0, the inspector 1–2.

Then every menu (the maintainer: "No menu should blink ever"): no `Commands` reads state any more, and the
Tools, Run, View ▸ Inspector and File ▸ New … Session menus are AppKit items inside SwiftUI-authored
shells (ARCHITECTURE.md, "The menu bar never rebuilds"). `scripts/test-menu-bar.sh` (a lane of every
full `test-unit.sh`) counts main-menu removals: on `956ee992` 10 in 10 switches between two
projects' tabs and 6 in 6 preference edits; now 0 across every transition it drives.

Still open:
- **Key-window changes are not driven by the gate.** It never activates (so it takes no focus on
  this Mac), and an inactive app has no key window: focus changes between Flight Deck's own
  windows, and focused values, can't be exercised there. No `Commands` reads a focused value any
  more (`MenuBarStabilityTests`), and items inside SwiftUI's own menus survived every
  reconciliation measured, but a rebuild SwiftUI makes on activation or a key-window change is
  unmeasured. `AppKitMenuSlot` puts the items back a turn later if one ever happens; that would
  show as a blink inside an open menu, not in the bar. The UI-test Mac's screen was locked all
  afternoon, so the activated run could not be repeated there.
- **"Opening the inspector renders blank columns"** — fixed 2026-10-12 (`inspector-blank-columns`),
  see the next section.

### Opening the inspector blanked every column (fixed 2026-10-12, `inspector-blank-columns`)

The maintainer, on the Release from `118e6db0`: with the inspector open the session sidebar, the Intakes
list and the inspector were empty panes, and the plan would not scroll to its top; hiding the
inspector brought them back. Not a redraw loop: the Notes rail set the window's minimum height.
SwiftUI takes a window's minimum content size from its content measured at a zero proposal; at
zero width the rail's vertically fixed-size text (its footer, each unplaced note card) wrapped a
character a line. Measured in `ProjectViewInspectorLiveTests`: the window's minimum height went
349 → 833 pt on Notes with no notes, 3,322 pt with three unplaced notes, and an offscreen 700 pt
window was grown to match. A window that cannot grow that tall lays out taller than itself,
anchored at the bottom, so every column's top is off screen. `4e13c49d` made Notes a remembered
mode the inspector opens onto; before it the rail showed only while the plan held focus.
The lane now has no minimum height (it fills and clips, as it always drew) and the footer is no
longer fixed-size; `testTheNotesRailLeavesTheWindowItsHeight` pins the minimum on both modes.
`PlanningInspectorUITests` (fixture `-FlightDeckPlanningFixture shaping`) drives it in a real,
key window and checks every column for ink in the window's screenshot.

Still open:
- **The inspector can push the detail split past the window's right edge.** In the same offscreen
  1000 pt window, Rounds open, the inspector's split view (plan pane + inspector, minimum 840 pt)
  sat in a 634 pt slot and ran 202 pt off the right edge; the window's minimum width (920) does
  not count the Intakes column beside it. Not what the maintainer saw (his window was 1,862 pt wide), so
  left alone. It shows in `PlanningInspectorUITests`' own screenshots at the app's default
  window size: the inspector's Rounds segment is cut off at the right edge, and the plan pane
  slides under the Intakes column.
- **`testOpeningTheInspectorSettlesWithEveryColumnDrawn` flakes**: one store publish from the
  window's clock in its 2 s idle sample (root 1, detail 2, inspector 2). Run alone on this Mac
  on 2026-10-12 it failed 3 of 4 runs without this fix and 3 of 4 with it; it opens on Rounds,
  where the rail is not mounted.

## Rounds timeline editor (2026-10-09, `rounds-timeline-editor`)

The Rounds editor is the round timeline and the main view's round cards and live header draw the
same `RoundChip` (ARCHITECTURE.md, "Round chips and the rounds timeline"). What remains:

- **GUI-unverified.** Pinned by `RoundParticipantsTests`, `RoundTimelineTests` and the offscreen
  `RoundsTimelineRenderTests`; the two-way pick (main view ↔ inspector), the strip following a
  cap's stepper, and the card strip scrolling to a round picked in the inspector have not been
  clicked in the running app.
- **No per-round overrides.** A chip picks a round, but the pickers still set the role for the
  whole stage; the caption says so. Per-round agents would need a config model change.
- **Fresh eyes and dedup sit in the Polish strip** after the numbered rounds (they run on the
  polisher); they have no row of their own.
- **A Sketch shows no Polish row.** With no polisher the planner plans no polish, fresh eyes or
  dedup; the disabled polish controls and their explanation that used to show are gone with it.
- **A round planned but not yet run picks nothing in the main view** — there is nothing of it
  there to show. Only done and live chips move the main view.

## Keep a host awake while plugged in (2026-10-09, round 2 `hosting-keep-awake`)

Shipped: Settings → Hosting → "Keep this Mac awake while plugged in", held by the macOS hostd
(`KeepAwakeHolder`). Open items:

- **Unverified live on the UI-test Mac**: that holding `PreventUserIdleDisplaySleep` stops the
  screen saver as well as display sleep there (Apple documents the display half; the screen-saver
  half is the behaviour video players rely on, not observed here), and so that the screen no
  longer locks between UI runs. Check `pmset -g assertions` and leave the Mac idle past its
  screen-saver delay.
- **`holding` means "asked IOKit", not "IOKit said yes".** `IOKitPowerAssertions.hold` returns an
  empty assertion when `IOPMAssertionCreateWithName` fails, and the status line would still say
  "Keeping awake". Not seen; the fix is a `PowerAsserting` that reports failure.
- **No CLI on a macOS host.** The macOS hostd has only `serve`, so a headless Mac host is set by
  writing `hosting.json` before a hostd restart, or by sending `{"on":true,"t":"setKeepAwake"}` to
  its admin socket. A `flightdeck-hostd keep-awake on|off` subcommand would be the tidy form.
- **Linux: not applicable.** A Linux hostd answers `failed`; it has no display session, and its runs
  already hold `systemd-inhibit` sleep locks.
## Dialogs read off the terminal screen (2026-10-11, branch `phone-screen-menus`)

claude's own TUI menus (`/login`, `/model`, resume pickers) and its OAuth sign-in are offered to the
phone from the screen — `docs/HANDOFF-phone-answering.md`, "Dialogs that exist only on the screen".
What remains:

- **The screen after a sign-in is uncaptured.** Nobody has seen what claude draws once a code is
  accepted (success + "Press Enter to continue", or a further menu). It degrades to "Waiting for
  you". `docs/MOBILE.md` item 96 is the capture.
- **Never run on hardware.** The real end-to-end `/login` from a phone — the in-app browser, the
  system Paste button, the keyboard over the code field — is `docs/MOBILE.md` item 95. Unit suites,
  the replicator's drift check and `scripts/livefuzz/loginfuzz.py` (a live claude through the
  paste-code screen, nothing pasted) are what was run.
- **Only `claude.com`'s authorize URL.** The Console-account sign-in (login row 2) redirects through
  `platform.claude.com` and is deliberately not recognised: no capture exists, so it stays "Waiting
  for you" rather than a card built on a guess.
- **Unnumbered menus are out of scope on purpose.** The first-run theme picker draws `❯ ✔ Dark mode`
  with no numbers and gets no card; `ChoiceDialog`'s rules were not widened for it.
- **Other agents.** Claude only. Another agent's screen is another grammar and marker.
- **The pyte/Ghostty gap.** The captures and the live harness render through pyte at 140x45; the Mac
  reads Ghostty's viewport. If Ghostty joins a soft-wrapped URL into one line the rejoin is a no-op,
  and if it pads or indents differently `ChoiceDialog.menu` fails to no card, not a wrong press.

## Claude's "This session belongs to another account" dialog (2026-12-16)

Fixed by `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1` for moved tabs (ARCHITECTURE.md). Probed on claude
2.1.349 with a synthetic transcript: the dialog appears, `--fork-session` does not skip it, and the
switch does, keeping the conversation id, through a real turn. Open:

- **The switch is in claude's changelog (2.1.339) but not its env-vars page.** If claude drops it,
  the dialog returns and `testAMovedConversationResumesWithClaudesAccountDialogOff` still passes.
- **A tab whose shell is already running keeps the environment it was launched with.** It gets the
  switch at its next launch.
- **Not tried in the real app:** run `/switch-account` on a live tab and check that it comes back with
  no dialog, under the same name.
- **A tab renamed "(Branch)" by an earlier move keeps that name** until it is renamed by hand.
- **hostd is rebuilt for both architectures (2026-12-16, `INSTALL PASS`) but not published.** It picks
  up the lock wire in FleetKit. The build still names `hostd-v0.3.4`, published 2026-11-10, so the
  app's installer digest does not match that release. Bump the version or replace the assets by hand
  (docs/HANDOFF.md, "Releasing the Linux host").
- **A conversation some organizations pin ("Claude Code resumes the conversation only under that
  organization") is a separate refusal** that the switch is not expected to lift. Not probed.
- **A fresh worktree cannot build without the main checkout's `Package.resolved`.** It lives in the
  git-ignored `.xcodeproj`, so a new checkout resolves swift-asn1 1.8.0, which fails with
  "Conflicting options '-Werror' and '-suppress-warnings'"; 1.7.4 builds.

## `/switch-account`: move a live conversation to another account (2026-10-12)

`flightdeck account list|switch`, the `account.list`/`account.switch` control requests, the live
path of `SessionStore.rollOver`, and the bundled plugin's `/switch-account` mod. See
ARCHITECTURE.md, "Smart sleep moves the lease" and "Local control socket". What is NOT verified:

- **No real GUI tab has run it.** Swift is unit-tested through the store with fakes
  (`AccountSwitchTests`), the control request over a real local socket, and the mod headlessly
  with `claude -p` and a fake CLI (it registers a bare `/switch-account`, passes its argument to
  `flightdeck account switch -- <arg>`, and a bare run calls `account list --json`). Nothing has
  killed and resumed a real claude from its own slash command.
- **The mod's dialog has never been drawn in a real FD tab.** `claude -p` has no surface, so only
  `claude plugin test` (terminal, desktop and mobile surfaces, by key) exercised the pane. How the
  Button rows look in Ghostty, whether Tab/arrows walk them, and whether Esc closes it are unseen.
- **Answered: a typed `/switch-account <target>` reads busy** (2026-10-15, reported live: "This
  conversation is mid-turn"); the picker was refused too whenever a background subagent ran. The
  move no longer refuses a busy tab: it waits out a 3 s grace, interrupts a turn still running,
  moves, and types a "Keep going" continuation when it cut work short (ARCHITECTURE.md). Unseen in
  a real tab: how long the command's own busy actually lasts (it must end inside the grace, or a
  typed switch costs the composer an Escape and a needless continuation), and whether one Escape
  into a real claude permission dialog ends the turn or hands it back for another call (the
  wind-down re-sends every 5 s for this). The continuation is dropped if the resumed claude
  flickers through busy while booting, the same risk the restart "Keep going" already takes.
- **The mod's output text** is shown as the command's output under "flight-deck:" (headless); the
  toast after a picker choice and what the person sees as claude is killed 0.8 s later are unseen.
- **A paired phone has no path** (local only, by design).
- **The old account keeps a stale copy** of the transcript, as with a thaw rollover.

GUI check for the maintainer, in a Release build with two claude accounts in a pool:
1. In a tab with a short conversation, type `/switch-account` (bare). A pane titled "Switch
   account" should list the pool, its two accounts indented beneath it with emails and a
   "(current)" mark, then any unpooled accounts. Tab/arrows move, Enter picks, Esc closes.
2. Pick the other account. A toast says it is moving; within about a second the tab restarts and
   resumes the same conversation (ask "what did we just discuss?"), and a notification says
   "Moved to …". `flightdeck account list` from that tab now marks the new account `*`.
3. Type half a sentence, then run `/switch-account <email>` from another tab via
   `flightdeck account switch --session <id> <email>`: the half sentence returns unsent.
4. `/switch-account nope` answers with the list of valid choices; `/switch-account <pool>` with
   every other member over soft answers that nothing is below its limit and moves nothing.

## Orphaned agents after an account move or a swap (2026-10-15, unresolved)

Five conversations each had two `claude` processes, the older one under an fd-abduco daemon whose
socket path had since been taken by a newer daemon, so nothing could reach it:

- `ca1b2dcb` ("Flywheel Planning"): Summer Friday claude from 10-13 12:18 survived the tab's
  move to Default at 10-15 17:09. It kept writing the tab's usage file, which billed Summer
  Friday's numbers to Default (c9cabb58 now attributes by config home) and was the source of
  the stale 71% that let ⌘N lease Summer Friday at 92% (448b1e3d).
- `f7f7dec9`, `1b1f66bb`, `f4b9789f`: second daemons started 10-13 20:46, the time of a release
  swap; the older daemons were never terminated.
- `a4c9067b`: a 10-05 daemon with no socket file, beside a different tab resuming the same
  conversation since 10-12.

All five older pairs were reaped by hand on 10-15 (SIGTERM claude, then daemon). The build that
ran the 17:09 move already had `terminateCore`'s argv fallback (3cdacb66), and the unified log
kept nothing from it, so why the move missed daemon 46819 is unknown. Next step: reproduce a
`/switch-account` on a tab whose daemon predates pidfiles, with `log stream` on the
`DaemonControl` logger, and have restore/reconcile flag any conversation with two live claudes.

## Task views and inline review (2026-11-02, branch `feat/task-graph-views`)

Live-checked on the UI-test Mac by `TaskViewsLiveTests` (`FD_TASK_VIEWS_LIVE_DIR=<dir>
FD_TASK_VIEWS_BR=<br> FD_TEST_FILTER=TaskViewsLiveTests ./scripts/test-unit.sh`): an on-screen window
over a real `IntakeService` and a real `br` store, driven by window events, photographed and read
back with Vision. What it could not drive, and what is still open:

- **Not driven by the harness: popovers, Delete, sheets, pinch.** The ssh-started xctest is refused
  activation, so its window is never really key: SwiftUI popovers (the drop's cascade) close at
  once, keyboard focus never lands in the task views (Delete on a task or an edge does nothing), the
  review bar's Send Back… opened no sheet, and synthesized magnify events do not reach the canvas.
  The steps after them ran through the same calls (`TaskEditActions.drop`, `removeEdge`,
  `IntakeService.sendBack`). Check these four by hand, or give the harness an activatable host.
- **The graph keeps its camera when the inspector opens.** Opening the inspector beside the graph
  narrows the canvas and cuts off its left wave; zoom-to-fit puts it back. Refit (or keep the
  selection in view) when the viewport shrinks.
- **The minimap covers the last wave in the plan's Task Graph tab**, where the canvas is short.
- **Back in review after a send-back, the header's round summary omits Your review and Revise**
  (it still reads Triage · Draft · Refine · Encode); the strip shows them only while shaping.
- **The cycle callout can run under the inspector** at the right edge of the canvas.
- **Pinch frame time is unmeasured** (above); pan at 150 tasks / 314 edges measured 120 fps on the
  UI-test Mac's 120 Hz display, layout 6.4 ms median, 21 ms max.
- **Scroll and zoom are unit-tested, not tried on a trackpad.** Scroll pans and ⌘-scroll zooms
  about the pointer. In the plan tabs, a plain scroll is the page's. Check by hand that ⌘-scroll
  zooms over a Task Graph tab inside the intake document. The hosted test uses a plain
  `ScrollView`, and a hit test that lands on the root hosting view would silently never zoom. In
  the takeover, the "nothing drawn over it" check only compares against the canvas's own host.
- **`setRating` / `confirmDrift` have no state guard** (they act outside review). Adding one changes
  behaviour the phone review (`fc-mobile-review`) relies on, so agree it with that branch first.
- **The triage graph is decoded from disk on the main actor at every use**, which after release
  means every agent write. It is unmeasured: there was no intake graph file to time.
- **Kept from the task reviews:**
  - The edge hit test uses the polyline, not the drawn curve.
  - A send-back round trip clears drift confirmations and ratings; the sheet promises only edits and drops.
  - `IntakeService.reviseDiffs` is not pruned for released intakes; trash and archive do prune it.
  - `commands.jsonl` is re-decoded each tick while a command is pending and the runner can't start.
  - Older builds read a newer intake without its review drops (forward-only).
  - A whole-release skipped op never reads "not released".
  - A review checkpoint's previous set is loaded and diffed on the main actor.
  - A ghost with its own op and a second dropped op offers only one Restore.
  - A field editor that goes away without reporting it lost focus can hide Release's ⌘↩.
  - Each dimmed or ghost card draws in its own layer every frame. This is unmeasured: the live pan ran with nothing dimmed.

## Canvas: what Task 11 measured and did not close (2026-10-31, `feat/canvas-ts-engine`)

The acceptance report is `.superpowers/sdd/2026-10-24-visual-companion-canvas/task-11-report.md`; the behavior is in
[CANVAS.md](CANVAS.md), "Acceptance, recovery and performance". What is still open, in order of cost to a user:

- **Recovery is still not under 2 s at the benchmark size; fix round 1 changed what it costs, not that it is large.** Same corpus (1,000 nodes, 10,000 events, 100 checkpoints; Node 26.11, the developer Mac; `task-11-fix1-corpus.json`):
  393.6 s by full replay and 481.6 s from a snapshot plus a 100-event tail, 7.6 GB peak, before; 133.7 s and 149.3 s, 3.0 GB peak (that process also holds the writer's host and bundles, so recovery alone is lower), after; same state hash and the same
  10,000-entry request index. What changed: recovery is one streaming pass over the stored journal in pages (each event hydrated and replayed once, where it used to replay the snapshot's embedded prefix, then everything, then again in `reload`); no document state is retained
  per revision (one keyframe per 32 events, the rest rebuilt on demand); a snapshot is a compact record checked against the replay rather than a copy of the journal; and checkpoint, restore, annotation, feedback and fork commits validate against a fork of the validated
  journal (checkpoint commit at 1,000 nodes 97 / 91 / 94 / 97 ms at 50 / 100 / 150 / 200 events, was 0.62 / 1.19 / 1.76 / 2.39 s). What did not change: every event is O(nodes) to validate and hash (about 13 ms at 1,000 nodes), so recovery is O(history x nodes), and a snapshot
  still cannot shorten it, because skipping the prefix would mean trusting the snapshot instead of replaying the retained records (the reviews required the replay). Recovery has no fixed deadline now; it has a 20 s stall deadline that every bridge call re-arms. The earlier
  extrapolation "about 2 minutes per checkpoint near 10,000 events" was never a completed production submit at that size, and is superseded by the flat per-commit cost above (measured to 200 events only).
  Open: an incremental or sharded validation that keeps every provenance check but does not re-hash the whole tree per event.
- **Native archive import is DEFERRED, not implemented (first release); there is no garbage collector either.** Ruling recorded in the SDD `progress.md`: the first release supports `html.import` (legacy markup, bound to its complete intent) plus durable state, raw
  journal/blob export (`canvas export ID --out DIR`) and static checkpoint export, matching the approved design ("a legacy HTML import path and an explicit export path"). The cost to users: an exported archive keeps every durable byte, but no supported command reads it back, so a lost canvas
  cannot be restored from one yet. The Task 11 plan's "export/import bundle" roundtrip line is therefore only partly met: `testAnExportCarries...ItsRequestsReconstructTheSameBytesThroughAppend` rebuilds each append request from an export and replays it through `append` (a synthetic fixture,
  one event per request, no outbox state), which is reconstruction, not an importer. A later importer needs its own design (descriptor authorization, identity remapping, missing-version handling, a semantic roundtrip). Nothing deletes a blob or an event (a test asserts the
  storage sources contain no delete), so "protect in-progress exports from collection" holds only because collection does not exist; a collector needs the reference trace and the in-progress export marker the spec describes.
- **`html.import` made before intent binding is refused on retry.** Imports are now bound to a hash of their complete intent in their event IDs. One made by an earlier build (IDs without the hash) cannot be verified, so a retry of its `importId` is refused `import_conflict`; use a new ID.
  No such import exists outside development.
- **The version bump read-only-s older checkpoints.** Fix round 1 changed engine and renderer bytes (renderer 2.5.6, engine `recovery-1.0.0`), as every earlier round did: a canvas whose latest checkpoint pinned an earlier kit manifest is read-only (`missing-version`) under this build until a
  migration exists, and exporting such a checkpoint's pages refuses `version_missing`. The journal, reads and raw export are untouched. No canvas with checkpoints exists outside development.
- **The Task 10 CLI tests were never running, and `--out` could not be parsed.** `CanvasCLITests` had its Task 10 tests declared inside `extension XCTestExpectation` (a missing brace), so XCTest never discovered them, and `--out`, `--screen`, `--viewport`, `--intake`
  and `--visual` were missing from the CLI's value-flag list, so `flightdeck canvas export-checkpoint ID CP --out DIR` and `create --intake` were refused ("--out requires a value"). Both are fixed in fix round 1 (the flags are listed, the tests are discovered); the Task 10 export, snapshot and
  intake create paths had only been exercised through the socket, not through the CLI parser.
- **Engine idle eviction does not exist.** The spec says an idle engine MAY be disposed; closing a canvas keeps it, and a measured idle run shows it
  stays ready. The stream registry does drop an idle producer, after 60 s, and only when the next envelope arrives: a producer that disconnects is
  noticed 60 s later, not at the disconnect.
- **Rendering an old checkpoint's export from its pinned blobs.** `export-checkpoint` refuses `version_missing` for any checkpoint whose renderer is
  older than the current one, because the markup comes from the current build's render plan. The pinned renderer, catalog and profile bytes are
  retained, so an exporter that runs the pinned implementation could draw them; none does.
- **Native RED tests for the first Task 9 round were never run.** The first round's native tests (project access, adapter host, bridge pieces) were
  written alongside the code and only run green; there is no log of them failing against the code they test. Later rounds have RED logs.
- **A CLI stream disconnect is detected only after 60 s idle** (above): there is no connection-level signal from the socket into the registry.
- **Transient storage APIs in the project adapter.** Its `WKWebsiteDataStore` is non-persistent, which keeps website data off disk and apart from the
  shell's. It does not disable in-memory cookies or page-lifetime storage and caches, and none is blocked on purpose. A project
  that needs them works until its view ends; one that must not is out of scope.
- **GUI evidence is one machine and one OS, and the SwiftUI attachment's input is not physical.** The consent alert, the canvas window and the adapter pick were driven by real mouse and keyboard events (an XCUITest
  launching a small app) on macOS 15.7.2. macOS 14 has no host, and the only macOS 26 machine is the developer's, so a visible macOS 26 run (kit focus, raster, native effects) is unverified. `CanvasAttachmentView` is
  exercised in a real window, but a process started over ssh cannot post window-server events there (`CGPreflightPostEventAccess` is false), so its clicks are queued to the application: they run hit testing and tracking
  but not the window server; typing that cannot reach a focused field falls back to calling the text editor's `insertText` directly, which does not verify hardware keyboard routing, and the navigation-delegate observations are an indirect proxy for the order of SwiftUI's `updateNSView` calls, not a trace of each one. A UI test that hosts the attachment (it needs FleetKit, so it cannot be the small app) would make them physical; SwiftUI's buttons are neither `NSButton`s nor in an in-process accessibility tree, so
  the test clicks where the layout puts them. The Flight Deck app itself cannot be the app under UI test for Canvas: under `-FlightDeckResetState` Canvas is off and the control socket is not started.
- **A hidden canvas's timers.** A first perf run waited 50 ms for a frame between commits in a hidden page and measured 1.4 s per commit; the rerun without that wait did not reproduce a timer delay. The commit path uses no
  timer, but the adapter's one-second recovery watch and the preview's 5 s call timeout do. Whether WebKit throttles them in a long-hidden canvas, and how late adapter recovery then is, was not established.
- **Recovery cost per event is O(nodes)** in real WebKit too (before fix round 1: 9, 26 and 70 ms per replayed event at 60, 300 and 1,000 nodes; only an empty canvas recovered in 115 ms). After it, a 1,510-event journal at 1,000 nodes recovered in 27.9 s and 31.5 s kill-to-ready on m3 (macOS 15.7.2); 60 nodes / 301 events now take 1.5 s and 1,000 nodes / 70 events 2.8 s (were 2.8 s and 5.0 s).
  Dividing the old 2 s budget by the 60-node per-event rate gives about 220 events, an **estimate**, not a tested boundary.
- **Live-model token measurement.** Output tokens at equal rendered quality were not measured; the benchmark is an offline estimate (CANVAS.md,
  "Measured costs").

## Confined opencode on a local model (2026-11-05, wave 2 stream I)

- **A slow sender can hold both body-check slots.** The login proxy checks at most two local chat bodies at once, and each read has only the 120 s idle timeout. A client that sends one byte every 119 s keeps a slot, so two of them make every other chat request wait 120 s and then get a 503. Through the VM or Docker this harms only the agent's own turn; on the sandbox's loopback port any local process with the right `Host` could do it. Fix: one overall deadline for reading a body (for example 60 s plus a size-based allowance). Review: `rereview2-I`, Low 1.
- **A local `GET /models` with a body forwards that body.** Harmless (no model named, headers filtered, `Connection: close`); refuse it for tidiness.
- **The Zen path still forwards every agent header.** Dropping `X-Original-URL`, `X-Rewrite-URL`, `X-HTTP-Method-Override`, `Forwarded` and `X-Forwarded-*` is defence in depth only, and needs an agent image rebuild for the Docker nginx.
- **An orphaned `flightdeck-agent-vm` helper outlives a killed parent for minutes**, holding its VM (seen on master too). The parent-death watch from stream H does not end it promptly.
- **`OPENCODE_CONFIG` reaches the VM and containers as a Mac path.** Harmless unless that file sits in a readable folder; strip it from the guest environment.

## Launches after a machine crash: PATH, Agent Mail lock, display wake (2026-11-08)

Fixed on master: the login-shell PATH lookup retries, Agent Mail boots take turns and retry on a
busy lock, `flightdeck new` reports the real launch result, and launches wake a sleeping display
without blocking the main actor.

- **The non-blocking wake has not been tested against a display that was really asleep.** The
  display stayed on for the whole 45-minute wait, and nothing forced it off while it was in use.
  Unit tests cover the path. To check: with the display asleep, run `flightdeck new <project>`.
  A tab must open, and `pmset -g log` must show "Flight Deck is opening a terminal", then "Display
  is turned on". The diagnosis rests on two logged wakes (06:45:04 and 06:45:35): WindowServer
  reported Did Wake 0.26 s after Will Wake, and the app received `kCGSDisplayDidWake` 1.5 s after it.
- **Other callers still use the blocking wake on the main thread:** `respawnSurface` (Restart
  Terminal), `openSignInSession`, `newSession(in:)` from ⌘N, `wakeIfAsleep` and the `restore()`
  wake. Someone is usually at the Mac for the first three, `wakeIfAsleep` retries on its next tick
  and `restore()` ignores the answer. Any of them can refuse or wait 1.5 s on a display that did wake.
- **An outside program that holds the Agent Mail lock past the retries still fails the launch**,
  after about 7 s and with the lock's own reason. It took a non-stop `am` writer to trigger this.
- **The collision with the app's own startup `start-session` was not reproduced live.** No `am` was
  running during the final runs. `AgentMailBootLockTests` and `FlywheelSpawnTests` cover it.
- **Two tests fail on master, before and after these fixes:**
  `FleetServiceTests/testANewSessionFromThePhoneForAnAgentWithNoAccountLaunchesThatAgent` and
  `FlywheelSpawnTests/testCodexSessionInAFlywheelProjectIsStampedWithTheBootedIdentity`.
- **Leftovers to clear by hand:** unused Agent Mail identities from the live tests, including
  program `lock-test`; the superseded worktree `flight-deck-worktrees/am-boot-lock` with its
  uncommitted changes; the merged branches `fix/login-path-retry`,
  `fix/am-boot-lock-and-launch-report` and `fix/wake-display-on-launch`.

## Companion repos, `--include-repo` (2026-11-09)

Landed on `feat/include-repo` (ARCHITECTURE.md, "Companion repos"; spec
`docs/superpowers/specs/2026-11-09-include-repo-and-on-online-design.md`). What it left:

- **Nothing a run changes inside a companion comes back.** Ruled out of scope, as for submodules:
  the run's output ends with a `flightdeck: warning:` line per companion whose tracked files it
  changed, and those edits stay on the host. Scratch files a build writes into a sibling repo are
  deliberately not reported (the check is `status --untracked-files=no`).
- **Per-slot copies cost disk.** Each pool slot carries its own companion worktree and the
  companion's build output; a shared companion pool across worktrees was ruled out (a second lease
  per run, and runs on different companion commits would serialize). A slot's companion bytes count
  under the main worktree's row in `host ls --disk`, and the companion's own store is a row of its
  own, so a large `jsengine` shows up twice by design.
- **Companion stores are only pruned by their own repo root.** `host prune <main repo>` deletes the
  slots (and the companion worktrees in them) but not the companion's store; its stale worktree
  record is pruned by the next placement or hourly `gc`.
- **`recipe ls` does not show `include_repos`, and `recipe add` over an existing recipe drops it.**
  `WireRecipe`/`WireRecipeBook` are copies of the recipe shape that predate the key (as for
  `orphan_timeout`); the file parser, `recipe check` and the writer's round trip handle it.
- **`path:dest` splits at the last colon**, so a path that itself holds a colon needs an explicit
  `:dest`.
- **A CLI newer than its app would drop `--include-repo` silently** (an app that predates the key
  ignores it). They ship in one bundle, so this needs a stale `flightdeck` on `PATH` in front of the
  tab's own; the per-tab `FLIGHTDECK_CLI` normally prevents it.
- **`existingCheckout` (exec after a hostd restart) rediscovers the main worktree only**, so the
  lease's ref has no companions. Harmless today (exec reports no companion changes), but a feature
  that reads `lease.ref.companions` on an exec lease would find none.
- **Unverified live:** a real quarry run against jsengine on jeeves/testq. Sync, placement, results,
  retention and version skew are covered by tests on both hostds (including a Mac controller
  against the Linux hostd), but not by that job.

## Wedged checkouts, lost runs and slow `sync.tips` on the test queue (2026-11-09)

Fixed and released in 0.3.3 (ARCHITECTURE.md, after "Checkout retention"): a checkout that held
read-only build output (a 0555 directory) was half-deleted, because `removeItem` stops at the first
entry it cannot unlink and the error was ignored. `git worktree add --force` then failed with
"already exists" (exit 128) on every later run of that worktree. `FileManager.removeTree` now
makes the tree's directories owner-writable and retries. The CLI's reconnect budget went from 30
to 120 attempts (about 2 minutes), so an attached run outlasts a release swap. What is still open:

- **jeeves still runs the old Linux hostd.** Its container uses `flightdeck-hostd:lanes-20261108`,
  built before the fix. Until that image is rebuilt from a hostd at 0.3.3 or later, read-only build
  output can wedge a checkout again. A wedged slot has no `.git` and a 0555 directory under
  `server/_build/…/bundles/`. Clear it with `chmod -R u+rwx <slot> && rm -rf <slot>`, then
  `git worktree prune` in its store. On 2026-11-09, 27 such slots were cleared by hand on jeeves.
- **`sync.tips` timeouts on m3 under load are not root-caused.** At load 20 the `for-each-ref`
  behind it takes about 0.00 s, hostd runs at nice 0, `offload` uses `DispatchQueue.global()`, and
  `tips` takes no store lock. So the 10 s `HostLink.requestTimeout` is spent somewhere between the
  request and the reply, not in git. Not reproduced at load 40–83, because that saturates a
  machine the queue depends on. Next step: time each hop (controller send, hostd receive, reply
  write) on m3 during a real loaded window. Do not raise the timeout without that measurement.
- **The r23988 drop at 17:57 is not explained.** No swap ran, the app was up from 12:44 to 21:00,
  and the 17:02 sample shows an idle main thread. r23988 is not in this Mac's run registry, so it
  may have come from another controller. Check that controller's logs first.
- **"Lost Flight Deck before the run started" is not retried.** A run submitted while the app is
  quitting has no run ID yet, so the CLI cannot tell whether the host started it, and a resubmit
  could run it twice. A fix needs an idempotency key the CLI sends with the submit.
- **Five app-hosted tests failed on master before this work** (base `2feb8dbb`):
  `ClaudeStatusLineTests/testNoRateLimitsWritesNoFile`, `PlanLinksTests/testAccessibilityPressOpensTheLink`,
  a `FleetServiceTests` `session.new`-from-the-phone timeout,
  `SessionStatusIconLayoutTests/testTrailingCountRendersOnlyForBusyWithSubagents` and
  `FlywheelSpawnTests/testCodexSessionInAFlywheelProject…`.

## A fresh host gets the whole repo history on its first sync (2026-11-10, Quarry cloudq2)

**Measured.** A freshly launched cloudq2 (m6i.4xlarge, us-east-1) got its first five delegated runs
from one Quarry worktree. Times are CST:
- 05:06:33–48: the client (testq) starts the five runs.
- 05:06 → 05:18:32: about 12 minutes with no run created anywhere. This Mac's delegation records
  (`delegation/r28719…r28723.out`) were born at 05:18:32–05:19:25, the same moments hostd's
  `runs/mwakn6we-r1…r5` were born.
- 05:18:22: the workspace `workspaces/<controller>/<repo>/` appears. Its `store.git` holds
  1.3 GB, which is the repo's full history (the local pack is 1.09 GiB, 288k objects).

The host-side work after that took 2–5 min per run, so about 12 of each first run's ~15 minutes
went to this first sync. The split between `git bundle` packing on the Mac and the upload over the
Mac's Wi-Fi uplink was not measured; five identical first syncs ran at once.

**Cause.** `Workspace.tips` (Delegation/Workspace.swift:150–163) returns the store's tips: every
`refs/fd/heads/*` and this worktree's snapshot refs. The controller bundles everything not
reachable from them. An empty store returns no tips, so the bundle is the whole history of the
snapshot commit.

**Follow-up.** A run needs the snapshot tree and its includes, not the history. Options:
- a tree-only or shallow sync for a store with no tips: a bundle of the snapshot commit with
  `--depth 1`-style history cut, or a synthetic parentless commit of the same tree, with history
  backfilled lazily if a later snapshot needs a merge base;
- or let the host seed its store from a source near it (see the interim below) before the first
  `tips`.

Either way, the first sync to a fresh host drops from minutes to roughly the tree size.

**Interim, outside Flight Deck (Quarry side, proposal only).** Seed `store.git` at host boot from
a git bundle of master kept in same-region S3, and add one ref at master under `refs/fd/heads/`,
so that `tips` returns it and the controller sends only the commits since the seed. This writes
into hostd's private ref namespace, which is a hack the follow-up above would retire.

**Built instead of the S3 interim: `[infra.<name>] seed`** (ARCHITECTURE.md, "Seeding a host's repo
store"). The host fetches the remote's branch itself with a read-only deploy key sent over the
link (`sync.seed`), and syncs wait for it. The tree-only first sync above is still worth doing: it
needs no key and helps hosts whose repo is not on GitHub. What `seed` leaves open:
- **GitHub only.** `SeedRemote` pins github.com's host key; any other remote is skipped. Another
  host would need its own pinned key, never trust on first use.
- **A seed needs a hostd that advertises `sync.seed`**, so the first hostd release after 0.3.3.
  Cloud hosts download hostd from the GitHub release at boot, so nothing seeds until that release
  is published. An older hostd is skipped with `skipped (… hostd predates seeding)`.
- **`gh` ties the keys it adds to its own token.** Revoking gh's GitHub authorization deletes
  them; `infra ls` then shows `failed (… Permission denied (publickey).)` and `seed-key register`
  adds it again. The by-hand path (Settings → Deploy keys) has no such tie.
- **Measured live on Quarry cloudq2, 2026-11-10** (m6i.4xlarge spot, us-east-1, local master 704
  commits ahead of origin/master). Without a seed (20:24 UP): the first sync of quarry-warm sent
  227,129,418 bytes against 0 tips in 147.3 s, done 156 s after ready. With the seed (23:52 UP):
  the host fetched origin/master in 14.1 s, the first sync waited for it, then sent 23,167,742
  bytes against 1 tip in 21.5 s, done 39 s after ready. The `jsengine` companion repo (357 KB)
  is not seeded.
- **One unexplained skip.** The 20:24 UP's seed was skipped as "origin is not a github.com remote"
  for `git@github.com:QuarryApp/quarry.git`, which parses in a shell, in the app's seed-key
  handler and in an app-hosted test of `LiveStoreSeeder`. It did not recur on the next UP. The
  skip line now quotes the URL git returned; if it comes back, that line says what git saw.
- **Companion repos are not seeded.** `--include-repo` / `include_repos` repos (Quarry's
  `jsengine`, 357 KB) still sync their full history to a fresh host. Small for Quarry; a large
  companion would want `seed` per companion.
- **`infra doctor` does not check that the Tailscale OAuth client still works.** On 2026-11-10
  cloudq2's cloud-init failed with Tailscale "invalid key: API key … not valid" and the machine
  powered itself off, while doctor reported "tailnet mode on". Doctor checks only that a client is
  in the Keychain. A cheap validity probe (an API read with the client's token) would surface it
  before an `up` bills a machine that cannot enroll.
- **Full history, not shallow or partial.** Either would fetch less, but neither is proven to
  work with hostd's delta sync (the controller's bundle names the seed as a prerequisite, then
  `receive` fetches it, checks the tree and checks out), and that proof was the condition for
  using one. Untested, so not built.

## Infra terraform state is world-readable (2026-11-10, Quarry cloudq2)

`~/Library/Application Support/Flight Deck/infra/cloudq2/module/terraform.tfstate` is mode 0644. Terraform state stores, in plaintext:
- the rendered `user_data`, which can carry provisioning secrets;
- every data-source result;
- any `sensitive` variable value.

`sensitive()` hides values from plan output only, not from state. Any local user or process can read it. Flight Deck creates and manages
these files.

**Follow-up:**
- write state, and its `.backup`, with mode 0600 in a 0700 directory;
- fix the mode of existing state files on upgrade;
- optionally support an encrypted state backend for infra modules.

Found while designing a cloud store seed. That design was dropped in favour of a hostd-side Repo Seed.

## The idle-repo reaper and companion stores (2026-11-25, checkout lanes merged after `--include-repo`)

Checkout lanes (`37ed186a3`) added `pruneStaleRepos`: a repo directory with no checkout and no use for
`snapshotTTL` (24 h by default) is deleted whole. A companion repo (`--include-repo`) has its own repo
directory, but its worktree lives inside the main repo's slot, so the reaper sees it as having no checkout,
and a lease's `touch` stamps only the main repo.

Each run syncs its companions first, which stamps them, so a normal run is safe. A run that holds its lease
longer than `snapshotTTL` can lose its companion's `store.git` mid-run, and the companion checkout's git breaks.

Fix: treat a repo as held while a live lease's slot lists it in `.fd-companions`, or have `touch` stamp each
placed companion's repo too. Test: a lease with a companion held past `snapshotTTL` keeps the companion store.
`CompanionRepoTests.testGCEvictsTheSlotWithItsCompanionAndTheNextRunRebuildsBoth` now pins `snapshotTTL` the
way the retention tests do, so it still tests slot eviction rather than the reaper.

## Codex hook review on the phone (2026-11-25, `fix/codex-hooks-review-card`)

- **The screen behind "Review hooks" is not captured.** A phone answer of row 1 opens codex's per-hook
  list. Whether `CodexScreenPrompt` reads it as a card is untested. Capture it the way
  `Fixtures/Codex/hooks-review.captured.provenance.json` describes and add it to the veto corpus.
- **A codex TUI menu the reader does not know still reads `idle`.** Each new codex menu needs its footer
  added by hand (`CodexScreenPrompt.footers`). The same rule as `ChoiceDialog.menu` (last `›` on the
  focused numbered row) might be enough without a footer; check it against `tui-idle` and `tui-working`.
- **Unit gate failures on the UI-test Mac, also on master without this change:**
  `FleetServiceTests.testANewSessionFromThePhoneForAnAgentWithNoAccountLaunchesThatAgent` and
  `FlywheelSpawnTests.testCodexSessionInAFlywheelProjectIsStampedWithTheBootedIdentity` (no codex on m3),
  `SessionStatusIconLayoutTests.testTrailingCountRendersOnlyForBusyWithSubagents` (7.0 vs 0.0), and
  `ClaudeStatusLineTests.testNoRateLimitsWritesNoFile` (fails in the full run, passes alone).
- **hostd release is due, and the digest has drifted.** The 0.3.4 swap (cbe7affff) embeds the digest of a
  local `build/hostd-release` (`74c541f1…`), built after checkout lanes changed HostKit. The published
  `hostd-v0.3.4` (2026-11-10) has `SHA256SUMS` digest `7e3b8379…`, and the app installed before this swap
  already embedded a third (`fc45c657…`). So Add Host → Linux fails its checksum until a hostd release is
  published from these exact bytes (docs/HANDOFF.md, "Releasing the Linux host"), likely under a new
  `MARKETING_VERSION` since the tag exists.
- **The phone build installed but did not relaunch** (device locked, 2026-11-25 16:5x). Open the app once.

## Plan diagrams, Rounds editing and seat failures (2026-11-25)

- **The phone labels a running stage's roles "already ran".** The Rounds lock sends only `locked`, so the
  phone can't tell running from done. The Mac says "running now". Fixing this needs a field in `WireRoundsLock`.
- **Thread turns bill what the last round runner resolved** (`accounts.json`), not the project's account
  for the thread's agent. A thread on an agent no round seat uses runs on that CLI's built-in login.
- **The larkOS swarm was paused by the 22:06 restart** ("Swarm paused after restart · Resume").

## Gemini through the login proxy (2026-11-26)

- **The micro-VM still refuses Gemini.** Its in-process proxy (`AgentLoginProxy`, `AgentProxyRules`) serves one
  host at `fd-proxy`. agy needs `byName`: two Google hosts by their own names, 443, and a certificate naming them.
  On a Mac whose runtime is the VM, a Gemini seat reads "can't go through the micro-VM's login proxy yet".
- ~~**A Gemini turn longer than about an hour fails with 401.**~~ Fixed 2026-11-27: the proxy takes each renewed
  token mid-turn (`AgentTokenRenewal`, `fd-proxy-init`), and a turn needs 2 minutes of token, not 30.
- **agy's hosts were measured on agy 1.5.0 with one consumer (Google One) account.** A Workspace or Cloud
  account may use `cloudcode-pa.googleapis.com` (no `daily-`) or other paths; its turn then fails with a
  `fd-proxy refused` line in the log naming the host and path.

## Gemini login renewal and denied commands (2026-11-27)

- **No real turn has crossed a renewal yet.** The proxy's reload was tested live with a stand-in upstream
  (`testAProxyTakesARenewedLoginMidTurnAndRefusesABadOne`), and real agy turns pass through the new proxy, but
  none has run across a token's last 5 minutes. A turn that did shows `renewed the turn proxy's login`
  (subsystem `dev.flightdeck.FlightDeck`, category `AgentContainer`).
- **A request in flight when the old token expires may still get a 401.** nginx's reload lets open requests
  finish on the old token, which has 2.5 minutes left at the swap, so only a single generation request longer
  than that is at risk.
- **Gemini sometimes spends one reply to the 64K-token cap mid-turn** (a Polish 5 seat: 65,532 output tokens in
  one reply, then a 5.5 KB patch after agy's "keep your response shorter" retry). The answer is now taken
  (`HeadlessCommand.geminiOutputCapNotice`), but the wasted reply still costs about 10 minutes; nothing yet stops it.
- **agy 1.5.18 ends a turn on any denied command, even one denied by name.** In a container a Gemini seat now
  runs every command (`GeminiPlanningProject.containerFileContents`, the read-only mounts are the boundary), so this
  is fixed there. A seat confined by the Mac sandbox instead (no Docker) still has the command list, and the prompt
  note naming it; `git -C`, `<(…)` or `find` there still ends its turn.
- **Not always, though:** in the 2026-11-27 Multi-Line Draft seat a denied `find` was reported and the turn went
  on. What decides it is not known.
- **Why agy ran on for 2h25m after its result in that seat is not known.** `AgentResultWatch` now ends such a turn
  20 s after the line. The CLI's own triage runs in the app (`HeadlessRunner`) have no watch; they are short.
- **What removed that seat's heartbeat folder at 19:30:53 is not known** (the turn's teardown or a sweep; those
  lines were `info`, not kept). From now on `~/Library/Logs/flight-deck-agent-turns.log` names the path and the
  reason; read it the next time a container stops with `fd-watchdog: the heartbeat is unreadable`.

## Phone /switch-account and moving tabs (2026-11-29)

- **Why the Mac refused to type the lost `/switch-account` is unknown.** The prompt log shows
  `inject=false` on an idle claude tab with an empty composer, on every retry, but no viewport is
  logged, so the failing `injectionGate` predicate cannot be named. Log the screen (or the predicate
  that vetoed) when the gate refuses, so the next lost message says why.
- **The phone release from `df5f6bc11` installed but did not relaunch** (device locked). Open the app once.
- **hostd release is still due.** `build/hostd-release` was rebuilt from `df5f6bc11` (FleetKit changed);
  its `SHA256SUMS` digest `556deef5…` is what the Mac app now embeds. Add Host → Linux fails its checksum
  until a hostd release is published from these bytes (docs/HANDOFF.md, "Releasing the Linux host").
- **The first x86_64 hostd build after starting OrbStack crashed** (`swiftc -version` signalled 11 under
  emulation); the retry passed. If it repeats, `build-hostd-linux.sh` could retry that step once.

## Heartbeat in place, blocker replies and the Flight Control reliability audit (2026-12-04)

- **The heartbeat-stop integration test misses its 70 s bound under load.** `testTheTurnsContainersStopWhenFlightDecksHeartbeatStopsEvenWithThePidsUsedUp`
  took 93.6 s in the full gate and 71.5 s alone, at load average 65–90. Both containers still stopped
  themselves. It passed alone earlier the same day at lower load. The time goes to Docker removing a
  container that holds about 5,000 pids. Measure the split (watchdog fire vs removal) before you widen the bound.
- **The `fd-watchdog: the heartbeat is unreadable` stops (2026-11-27 entry above) were the rename race.**
  OrbStack's bind mount shows a file renamed into place as empty for about 0.5 s. The beat is now written in place.
  The same rename pattern remains in agy's mid-turn token renewal (`AgentTokenRenewal.place`). Fix it the same way.
- **A schema-repair turn starts before the failed turn's teardown**, so it never finds its conversation
  (3 of 3 container repairs). Run cleanup first (`RoundExecutor.swift` `attempt`).
- ~~**Released work is staffed only at release.**~~ **Resolved 2026-12-07 (branch `feat/fc-parallel-intakes`,
  Flight Control parallel intakes phase 1):** the swarm reconciler (`SwarmReconciler`) launches a swarm for every
  released intake with ready work and none running, wakes a parked one, and keeps one live swarm per intake,
  so a later release no longer takes another's slot. Ready work with no agent and no reason reads Unstaffed
  after 5 minutes. Kept for the finding: a swarm that stops with "nothing left to do" while tasks wait
  on a gate is never restarted. A later release then takes the project's one swarm slot, filtered to that
  release only. The intake reads "Executing" with nothing running.
- ~~**A swarm that pauses itself over failed launches stays paused**, a hung `br` freezes its swarm, a lost prompt strands its
  task, and an agent that asks a question holds its slot.~~ **Resolved 2026-12-08 (branch `fix/fc-stalls`):** see
  ARCHITECTURE.md, "Launches that fail". Left: only claude agents can be found lost; a task added after a release has no
  execution block, so no swarm takes it.
- **The full audit** (five reports, census, root causes and a five-pillar plan: a reconciler, leases,
  a typed retry policy, honest states, a journal) is outside the repo, in the sibling folder
  `flight-deck-audits/2026-12-04-flight-control-reliability/`. It names private projects, so it stays out of git.

## Phone image paste and the GitX pipe leak (2026-12-05)

- **Paste on a real device is not covered by an automated test.** The unit tests drive
  `ImagePastingTextView.paste(_:)` with a named pasteboard, and the UI tests type into the field.
  The long-press menu, ⌘V from a hardware keyboard and live growth to six lines were checked only by hand.
- **The full iOS suite was not run** for this change. Only `ComposerImagesTests`, `PromptComposerTests`,
  `PromptArrivalUITests` and `PromptKeyboardUITests` were run.
- **`ThreadRunnerTests.testStopTurnEndsOnlyThatThreadsTurnAndItIsNotRequeued` is flaky under load.**
  It failed once in the full logic lane (2,672 passed): the thread was still `.answering` just after the
  stopped turn's `endedAt` was set. It then passed 3 of 3 runs alone. The test waits on `endedAt` but asserts
  the thread status, which is written after it. Wait on both, or write them in one transaction.
  **Fixed in the test (2026-12-20):** it now waits for the turn to end and the thread to leave `answering`, then asserts
  `open`. Shown by a 0.3 s pause put between the two writes for one run: the old test failed with the lane's message,
  the new one passed.
- **GitX leaked about 2,900 pipes** and used up the kernel's pipe memory (new pipes got 512 bytes).
  That stalled every `xcodebuild` at CreateBuildDescription until GitX quit. A 'Pipe Leak' tab is fixing
  it in `~/Projects/OpenSource/gitx` on a branch and writes `docs/pipe-leak-analysis.md` there.
  Nothing goes upstream unless asked. Read its result. Until it is fixed, do not leave GitX open for days.

## Flight Control parallel intakes, phase 1 (2026-12-07)

Phase 2 (Flight Deck's own locks, with Agent Mail removed) and phase 3 (branches and landing) are the next two
sections. Phase 4 (the coordinator) is in `docs/superpowers/specs/2026-12-06-flight-control-parallel-intakes-design.md`
and needs its own plan.

- **Turning a project on while its Turn Off still runs** leaves it on but unwatched until the app relaunches
  (`FlightControlDisable.run` flips the setting first and calls `stopObserving` last). Keep a per-project
  "turning off" mark that Turn On waits for, or re-check the setting before `stopObserving`.
- **A swarm paused by hand before Turn Off comes back running** after Turn On.
- **`swarm.start` and the launch sheet do not re-check Flight Control at launch.** Only the reconciler does.
- **A full cap or pool is never Unstaffed, and has no time limit.** It is a stated reason to wait. So a full swarm
  reads by its agents' state (Executing, Stalled and so on).
- **The reconciler's cost is not measured.** Every controller tick (5 s a live swarm) triggers a pass, and a pass
  resolves membership about three times. Measure it live with several intakes and a large graph.
- **Claims can be lost if the app quits during a relaunch's adoption.** `SwarmService.launch` persists without the
  stopped record before `adopt(from:)` ends. Phase 2's leases return a silent agent's task, but not this one: they
  cover only agents in a swarm record, and this claim is in none. Its task reads as worked on while the agent's tab
  is open, and Stalled 10 minutes after the tab closes. The agent also takes no file locks. A person must reopen
  the task.
- **Stopped swarm records are never pruned**, one for each intake ever run, and each tick rewrites `swarms.json`.
- **An adopted agent can lease a different account in its pool** than the one its tab runs on.
- **An archived intake's swarm is titled "Ready tasks" on the phone**; the Mac does not send archived titles.
- **The Mac header no longer shows a stopped swarm's banner.** It lists live swarms only.
- **The Flight Control UI test could not run.** The UI-test Mac had a Dropbox sign-in window and a Tailscale
  password prompt over the launch sheet, and master failed the same way. Its new restart assertion is only built.

## Flight Control parallel intakes, phase 2 (2026-12-07)

Flight Deck's own file locks, leases and commit guard replace Agent Mail (ARCHITECTURE.md, "Flight Control locks").
A to E are the five projects that had Flight Control on. Left:

- **An agent that exits before its first turn is not counted as a failed launch.** Its lease returns the task after two
  minutes, so a swarm that tries again after failed launches does not wait longer, and two of these hold the task.
- **For whoever merges: until this branch lands, master's test suite runs the user's real `grok`, `agy` and
  `opencode`** for their sign-in checks (`models` commands with the user's logins, no model turns). Any test that
  builds an `IntakeService` can do it, through `SignInProbe.system`. Here that check runs nothing in a test that has
  not opted in (`CodexTestGuard`).
- **For whoever pushes: the leak hook refuses this branch on a false positive.** It reads a social network's name
  in the name of the test in `HookShapeTests` about a hooks folder linked into the tree. The name is in history
  (from `ef31b4aa7`), so renaming the test is not enough: the pre-push scrub must rewrite it.
- **A peer message could be lost while the sender was told "sent". Fixed on `fix/peer-send-loss`, not on master yet** (docs/PEER-MESSAGING.md,
  "Delivery and permissions"). The sender closed as soon as it had written, and a receiver that was busy then could not
  read the sender's pid (`LOCAL_PEERPID` fails with `ENOTCONN`), so it dropped the message. Now the receiver confirms.
  Left:
  - Claude's own inbox confirms nothing, so `sent` to a Claude tab still means only "written"; the answer says so with
    `"confirmed":false`. When it drops a message it sends a `peer_message_status` receipt with status `dropped`, and
    `PeerEndpoint.handle` ignores that status: it knows only held, denied, expired and delivered.
  - The ids that make a repeated send safe are kept on disk (`sends.json`), so they hold over a restart. A send that
    the app was cut off from has none, and a repeat of it can arrive twice: the CLI's text says so.
  - A helper from before this change can outlive its app. The next start of the app stops those that are certainly
    its own and logs the rest (`PeerOrphans`). Until then one can confirm a message that nobody hands on.
- **An edit made by a shell command takes no lock** (`sed`, a generator). Only the guard sees it, at the commit.
- **OpenCode has no edit hook, and the guard does not see its commits either.** The plan counted on the guard. But
  OpenCode runs commands in its account's `opencode serve`, which Flight Deck starts without a tab's variables
  (`OpenCodeServer.spawn`), and the guard does nothing without `FLIGHT_DECK_SESSION_ID`. So an OpenCode swarm agent
  can overwrite and commit a file another agent holds. Found by reading the code, not tried live. Left so in this
  phase: no logged swarm used OpenCode.
- **An agent with a background server left running never goes silent.** It counts as working, so it shows Stalled
  after 60 minutes with no output but keeps its task.
- **Hook facts not yet verified in a live run.** For each, if the guess is wrong, edits go ahead and only the guard
  catches them, except as noted:
  - Gemini (agy): whether it loads the plugin's hook as written, and what it does when a hook fails or times out.
    It could refuse the edit: it reads `{}` as a refusal.
  - Grok: the key that names the file (`toolInput.file_path` is a guess).
  - Claude: whether `/reload-plugins` loads a new hook group. If not, tabs already open get locks at their next restart.
- **In A, other tools act on Flight Deck's hooks folder.** `core.hooksPath` points at `.git/flight-deck-hooks`. A tool
  that resets it turns the guard off, though A's own hooks may still run. The next launch marks A, but leaves it so:
  turning Flight Control off and on puts the guard back. A tool that installs hooks into that folder
  (`git lfs install`) can overwrite a pass-through script, and then A's own hook of that name stops. The next launch
  marks A for that too, and does not repair it.
- **Dispatched projects have no task sync** (A, and any with its own `pre-commit` or `core.hooksPath`). Committing
  there does not also commit the task file.
- **A subfolder project's task sync hook does nothing.** Git runs it at the top of the repository, and it exits when
  `.beads` is not there.
- **Some moved repositories are marked at launch, not repaired:** one whose own hooks path was absolute and inside
  its old folder, like A's, and one that was alone in its old parent folder. Until someone fixes `core.hooksPath`,
  none of A's hooks would run.
- **What the cutover leaves, to remove by hand:**
  - the `am` program and its data, once for the whole Mac;
  - each project's `.agent-mail.yaml` (git tracks it in B and D);
  - every `AGENTS.md` that still names Agent Mail, which agents still read;
  - `am`'s `.cmd` and `.ps1` files in all five hooks folders, and `__pycache__` in A and E. In A's tracked folder
    these show as untracked files;
  - any hook of `am`'s in a version Flight Deck does not know, or in a folder outside the repository. The report
    names each one;
  - Flight Deck's backups, in `am-cutover/backup` in its state folder.
- **`hostd` needs a release.** FleetKit changed, and the Linux host builds it (HANDOFF.md, "Releasing the Linux host").
- **Leases:**
  - A hold (a task that two agents lost) can be lifted early. Any write to the task counts as a change: a re-estimate,
    a later release's comment, or a comment by the agent that lost it.
  - agy's `BLOCKED:` lines are not read: there is no real agy transcript here to test that by. So a blocked agy agent
    shows no card, can be sent a notice, and reads Stalled after 30 silent minutes. It keeps its task.
  - No screen says why an agent is Stalled.
  - The two-minute "process ended" rule rarely fires for Codex and OpenCode: any process of theirs on the Mac blocks
    it. A dead agent of any kind is missed if its shell still runs something. Either shows Stalled instead.
  - After a relaunch, an idle Codex agent is not nudged, and so keeps its task, until it does something.
  - Stopping and relaunching a swarm gives its agents three new nudges.
  - A return that fails is logged every 20 s.
  - `TaskActuals` counts a returned task as running until its next claim.
- **Locks:**
  - With nobody waiting, a committed file can take about 40 s to free (two sweeps).
  - Two Flight Control projects in one checkout (a folder, and one inside it) have separate tables, so an agent in
    each can lock the same file.
  - A sleeping or exited Claude tab that holds a lock cannot be asked: it has no inbox, so the command in the refusal
    fails. `lock wait` still works.
  - A very large commit has its paths matched against the locks on the main actor.
  - In a checkout git cannot read at all, each sweep runs git once for every held file, for at most 10 s in all.
  - `lock add <folder>` locks only that name, not the files in it; use `'<folder>/**'`.
  - A file with `*` or `?` in its name, or a `:` before any `/`, is not freed by its commit, only with its task or tab.
  - Every `lock wait` poll runs its own `git status`, and caller-named paths are resolved on the main actor. Neither
    cost is measured.
  - ~~A refused edit suggests `lock wait` even to an agent with no task, which is then refused that too.~~ **Fixed in
    phase 3** (`LockText`, `canWait`).
  - If the swarm cannot record a hand-off (the new agent has no name), the old agent still counts as holding the
    task, and can take the locks back.
  - An agent shown waiting because it said BLOCKED: can stay so until the next lock or `br` change.
- **Swarm:**
  - A swarm can go one agent over its cap while a replaced agent's successor waits for a free account in another pool.
  - A swarm stopped while it resets an agent that has just claimed, with the app quit before that ends (30 s at
    most), keeps the claim. Stopping during a prompt does the same today.
  - While every slot is busy, and no task is on hold, the swarm does not read `br ready`. A claim failure that is over
    still shows as waiting.
  - A tab the swarm opened but never prompted is reused with no reset. A peer message or a person may have used it.
  - `br` has no time limit. One that hangs stops its swarm's ticks.
- **Status:**
  - A task claimed by an open tab that is in no swarm reads Executing, whatever that tab does.
  - A stall in a swarm with no intake (one that runs all ready tasks) shows nowhere but in its notification.
  - An agent that says BLOCKED: on a prerequisite its intake owns but did not create (one not in the release's
    `idMap`) does not make the intake read Blocked.
- **Cutover:**
  - Not yet seen running: the launch work itself (Release only), its notification, and the sidebar triangle.
  - A problem that begins while the app runs is marked only at the next launch.
  - A launch ended by SIGTERM counts as a crash for the brake.
  - A `GIT_CONFIG_GLOBAL` set only in `.zshrc` or `.bashrc` is not seen: the login shell that is asked does not read
    them. A `core.hooksPath` set through it could be replaced.
  - A `pre-commit` script of Flight Deck's that was edited counts as guarded, because what it runs is not known.
  - Two checkouts of one repository with a relative hooks path: the second can wait for the next launch.
  - A hook that only mentions gitleaks is called a secret scan in the dry run.
  - A `state.json` that cannot be read stops every check.
  - With no `.beads` in a checkout, Remove Flight Control is not offered, although the hooks remain. They do no harm:
    the guard does nothing while Flight Control is off.
- **Agent names and notices:**
  - A new agent can get a dead agent's name, about 1 chance in 10,000, if the project's tasks have not been read yet.
  - `br` has no conditional update, so a claim made just as a release takes a task back can be lost.
  - A notice that a Claude inbox holds for approval more than a second later counts as told.

## Flight Control parallel intakes, phase 3 (2026-12-15)

A second intake works on its own branch, and its waves land on main through the project's tests (ARCHITECTURE.md,
"Lanes and landing"). Built on `feat/fc-lanes`, merged to master, not yet installed; the live trial with real agents is still to come. Left:

- **Not tried with a real agent or in a real project, and no landing has run against the real `br`.** Every git
  test uses real git in a temporary repository. The first real run should look at these: which wave counts as closed, whether the test
  command finds its tools, what the Integrator is told, and the Trash (no test calls the real `trashItem`).
- **The tests can still reach the control socket.** `GateRunner.environment` leaves `FLIGHT_DECK_CONTROL_SOCKET` out,
  but `flightdeck` is on `PATH` and, with no variable, finds the default state folder's `control.sock`
  (`Sources/FlightDeckTool/main.swift`); a caller with no token counts as a person. To close it: no `flightdeck` on the
  tests' `PATH`, or a caller kind for the tests that the socket refuses. Until then the approval screen is the control.
- **A stopped agent can wait for the approval and nobody is told** (R3). When the settings wait for approval and an agent
  stopped for code that is on main, main does not come in (right), but a lane with no closed wave has no landing and no
  standstill line: neither card nor alert names the approval until the person opens Settings. Fix: say
  `LandingText.needsApproval` on the card when the name is `.unapproved` and a stopped agent waits.
- **A finished intake whose lane was kept comes back to life at the next start of the app** (R5). A kept lane is tried
  again at each start; if the settings wait for approval then, `hasUnlandedWork` is true and `landAgain` launches its swarm,
  and the person gets "Landing stopped" for work that landed long ago. It ends by itself after the approval, but not when
  the settings file is gone (for example the main checkout is on another branch, or the file was deleted on purpose): then it
  stands until the project is set up again or the person stops the swarm. Fix: in `retire`, leave the record alone when
  the name is `.unapproved`.
- **A tag with main's name stops every landing** (R6). `symbolic-ref --short` answers `heads/main` when a tag `main` exists,
  so `notOn` says the main checkout is on `heads/main`, not on `main`, until the tag is deleted. It fails safe. Fix: ask
  `symbolic-ref -q HEAD` and compare with `refs/heads/` plus the branch name.
- **An approved file with no `main` follows git's default, which can change with no question** (R7). The person approves
  "which is now trunk", then switches the main checkout to another branch, and that branch is merged into lanes and landed
  on; a first `origin/HEAD` that names another local branch does the same. It is the one state in which a branch that the
  person never saw named is acted on. Fix: write the resolved name into the file at the approval, or keep it beside the digest.
- **A landing that halted because `main` did not exist stays halted after the name is put right** (R8). `.missing` halts
  with no cause, so an approval in Settings does not end it: the card keeps saying that the branch is missing until Retry or
  a new wave. The person was alerted, and Retry works. Fix: give that halt the settings as its cause.
- **`stack` and `stackName` are outside the approval.** A change needs no approval and is not on the review screen. With
  `perLane` the tests no longer wait for the shared stack, so a pull that flips it changes what runs at the same time.
- **If every slot is held by a stopped agent, the task they wait for gets no slot,** step back or not (the lane's cap is
  full of waiting agents). The alarm of a landing, or the card of a branch with no landing, is the only way out.
- **Owed on the UI-test Mac, which was offline again:** the full app suite and the UI suite on the merged branch.
  `SwarmUITests` passed there after its repairs (above), but master has moved since, and its new Tower, Guide, Bug
  Report and Stage classes were not run with this branch, since they open windows. The landing service's classes
  were run only as window-free classes here.
- **Owed on a phone:** MOBILE.md item 107. The new VoiceOver announcement of a stopped landing was never heard.
- **For whoever merges: a fault that master has too is fixed only here.** claude 2.1.347 prints the footer of its dialogs in
  lower case ("esc to cancel"), and a prompt could be typed into its folder-trust screen. Commits `a2af53407`, `8567024ea`
  and `dfb0c6ab3`, with their three captures, can go to master alone.
- **Left out on purpose:**
  - a stack for *selected* branches only. Shared, and one for each branch, are built;
  - a cap on agents for the whole project;
  - Retry on the phone, which says to handle it on the Mac;
  - footprints and the coordinator (phase 4). Until then two branches that change one file meet at landing.
- **Codex, for every tab and on master too: Flight Deck widens a read-only account.** With no sandbox chosen in
  Preferences, its control grant replaces `sandbox_mode = "read-only"` (and full access) from the account's
  `config.toml` with workspace-write. Fix: read that setting first (`CodexUserConfig` already does, for lanes) and
  send no grant, or a read-only one.
- **Routing shims are not first on `PATH`** in a zsh under nix-darwin, whose `/etc/zshenv` replaces `PATH`, nor in
  `bash -lc`. The cause is `RouteShims.shellIntegration`, so ordinary zsh tabs there are probably affected. fish works.
- **Branches and worktrees:**
  - **A project that ignores its whole `.beads/` folder cannot commit in a branch's worktree** while the task sync hook is
    installed: `git add -A .beads` fails. Its main checkout has the same fault today. Such a project should ignore
    `/.beads/*` instead (tested).
  - agy asks for folder trust in every new worktree, and a tab that nobody answers is closed after 2 minutes. Three in a
    row pause the swarm; the banner says why.
  - Commands of Codex and OpenCode do not see `BEADS_DB`. They find the right store through the empty `.beads`.
  - A commit that an agent makes on another branch, before it returns to its own, is not noticed. It never lands.
  - Tabs of a removed branch stay open, with their folder in the Trash.
  - A removed branch with submodules makes two items in the Trash. To read the second, name its folder to git
    (`--git-dir`, `--work-tree`). The disk space of either comes back only when the Trash is emptied.
  - A branch that could not be removed is tried again only at the next start of the app.
  - An upstream set on a branch can make `git branch -d` refuse, so a landed branch can stay.
  - Agents of main that were prompted before the first branch started are not told to take turns with the shared stack.
- **Waiting for code:**
  - A branch that has not taken main in for 30 days, and then gets a new prerequisite closed before that, starts without
    its code: the record is gone. Fix: forget a record only when every branch has its commit.
  - After a branch is squashed into main by hand and deleted, its closes hold nothing anywhere, also for a branch that
    has not taken main in.
  - **A squash made by hand with the branch kept** still holds a dependent task. `git cherry` sees a copy or a rebase of
    each commit, not one commit that holds several. A task in another checkout that depends on it stays hidden, with
    its reason on the task, until the code arrives or the branch is gone, and nothing lets a person say that
    nothing is missing there. (A landing's card has Retry for that.) Fix idea: ask `git merge-tree --write-tree <main> <commit>`
    whether merging the commit changes nothing. It said yes for a squash, and it needs no limit of 200 commits. It
    says no when main changed the same lines later, so keep `git cherry` for that.
  - **`git cherry` can take near-identical commits for the same, in three narrow cases.** The copy on main differs
    only in white space, since git's patch id leaves it out; a commit that changes only a file's mode; and main took
    the change and reverted it later (a real merge gives the same answer, so this one is not counted). Each needs a
    commit on main that is nearly the same. The harm is a wave noted as landed too early, or a dependent task that
    begins without its code. Nothing is deleted on that answer: removing a branch goes by `contains`. Above 200
    commits the answer is no, which is the safe side.
  - **A wait that no task stands for is not woken by a landing.** `BlockedAgentWaker` wakes an agent for a task that it
    names or that its own task depends on, and in a lane only once the code is in its checkout (so a rebase or an
    amend of the branch that closed the task is followed). An agent that stopped for a commit, a branch or a
    person's merge, with no task id, stays stopped until a person answers. This is what is left of the old item
    "a BLOCKED agent is not looked at again after a landing" (seen: days, for commits that reached main under new ids
    after a rebase). The two entries in "Swarm agents that wait for each other" cover the rest.
  - `closes/` has no writer lock, unlike `locks/`. Two app instances that overlap in a swap could overwrite each other's
    records.
- **Locks:**
  - `lock list` and `lock why` do not say which checkout a lock is in. Needs an optional field on `WireLock`.
  - After a restart, the locks of a stopped swarm's worktree are not checked against git. They end with the task or the
    tab.
- **Landing:**
  - In a project whose log has lines over 4,096 bytes (Xcode's), the list of failures counts as incomplete. So a main that
    is red goes to the Integrator each time. Safe, but slow. A test command that prints less avoids it.
  - A login shell of tcsh refuses `-lc`, so its user's tests can never pass. Fix: run them through `/bin/sh` when the
    login shell is not one of the known ones.
  - A test process that starts a session of its own is not ended with the run, and one in its own process group only while
    an app runs. One that belongs to another user can go on using `_landing`; that was tested only with a simulated error.
  - A file that git always shows as changed (line endings that are not normalized) stops a landing while it is so in the
    main checkout and the branch changes it. Commit it once in its right form.
  - A rename that changes only letter case is not seen on this file system, and the old spelling comes back.
  - Where `.beads` is neither tracked nor ignored, the cleaning of `_landing` removes its empty `.beads`. A test command
    that runs `br` there can then use another store.
  - **An ordinary agent tab is not refused** a commit of what a stopped landing left. The refusal covers the agents
    of a swarm only, because only they carry a claim.
  - **A very short first turn of a tab that is new to the app is missed:** the landing does not see that the tab was
    at work.
  - **A landing's file inside an untracked nested repository is not named** when git stops halfway. It cannot get
    into main that way: `land` then says that the file is in the way.
  - **A rename by case, or a link, that git left half done on a volume that ignores case** cannot be seen by any git
    command: git itself finds main's file there. A rename with other text in it is named.
  - **Not tested:** the longer time limit of the look at a halfway landing (a filter would have to run more than a
    minute); the three guards of round 3 (a commit between two git calls, the "landed" check by main's name, the
    start of the first look beside an answer of the Integrator), which are races between two awaits.
  - **A claim in a lane costs one `br show` for each working agent.** A landing pass (every 20 s) also asks `br` for the
    dependencies of each stopped agent while the project has closed tasks, where the waker asks once a minute. An
    unreadable answer skips that agent until the next pass.
  - **The stopped agent's note about main is kept in memory:** a relaunch of the app tells it once more.
  - **A lock with no file beside it is called a dead git's after 30 seconds**, by the lock file's time against the
    Mac's clock. That is a guess at "an agent's own git is done".
- **Projects whose agents use their own worktrees:**
  - The rule is a guess from names and dates. A project that names its worktrees by the end of a task id only
    (`app-lt-3x9`) is not recognised, and is offered branches. One with two old leftovers used lately can be held back
    wrongly. Either costs one decision in Settings (Set Up Anyway, or Stop Using Branches).
  - A swarm that started on main for this reason stays there while it runs, whatever the person sets up later.
  - The card of an intake that shares main for this reason offers no Set Up. The settings do.
- **Tests that fail without this branch:**
  - **`ScrollBodyCostTests.testASessionUpdateTheListDoesNotDrawDoesNotReDiffTheConversation`** fails when it runs alone
    (20 re-diffs for 20 updates, not 0), 3 of 3 on this branch and 3 of 3 on plain master, and passes in the whole
    phone suite. It depends on what ran before it, and it needs an owner on master. See "A closed project is one line".
  - **The two `IntakeThreadServiceTests` that see the thread runner started twice** fail the same way on master. The
    service starts it on its first tick, and the test's `pollTapes` starts it again. The app is not affected:
    `IntakeRunnerController.ensureRunning` returns at once for a runner that lives. Fix the tests to count runners.
  - **Two tests failed once in a full run under load and passed alone:** `ThreadRunnerTests.testStopTurnEndsOnlyThatThreadsTurn
    AndItIsNotRequeued` (a race between the end of a turn and the status write) and `IntakeSteerCommandServiceTests.
    testCreateRefusesAnUnknownProjectAndOneWithFlightControlOff` (a 15-second timeout with the main actor starved).
    Neither is touched by this branch.
- **Status and screens:**
  - The phone and the command line say "Waiting on gate" when only code is missing. The Mac says what it waits for.
  - A swarm in a branch that paused itself alerts after 30 minutes, as every system pause does.
  - A landing that is still stopped when a block over it ends is announced twice on the phone: it cannot tell the two
    apart. At the largest type sizes the phone's intake row needs a second layout, with the button under the text.
  - On a narrow card the swarm's own line is cut, and so is the project picker in Settings. Both are older.
- **The edit hook's timing, recorded:** 50 runs on the installed app, for a caller that takes no lock: p50 26 ms, p95
  79 ms, max 116 ms. The budget is p50 60 ms and p95 150 ms. Not measured there: an edit that takes a lock.

## Phone file viewer froze on a long table (2026-12-09)
- **Fixed in the file viewer only** (a56cde8a8): a long table is drawn in pieces of 12 rows or 8 KB. The plan
  reader and the timeline still draw a table whole, as one row of their lazy stacks. A plan or message with a
  table of a few hundred KB would freeze them the same way (1.2–5.7 s measured on the simulator for 404 KB).
- **Each piece sizes its own columns**, so widths can shift a little between pieces of one table.
- **The UI lane of `test-unit.sh` did not run.** The UI-test host 100.99.221.108 was unreachable over ssh. The
  logic lane passed (2752 tests); the phone suites for the change passed on a simulator.
- **Tessera `docs/FOUNDATION-OPEN-DECISIONS.md` line 71** is a stray line without a leading pipe. It joins the two
  section A tables into one, on the Mac as well as the phone.

## Agent sessions grouped under their intake (2026-12-10)
- **The phone's single status row shipped** (6e90ca58e): the intake's swarm is its row's pause/play button, its
  time left and its banner. The fact keeps "N of M tasks done" rather than the mockup's shorter "N of M done".
- **A tab is stamped with its intake from swarm records and logs** (`Session.intake`). A task tab that no swarm
  record or log names (opened by hand for an intake's task) stays loose; there is no way to set the stamp by hand.
- **Stamps are never cleared**, so a tab reused for another intake's task keeps its first intake.
- **The sidebar recomputes intake groups on every render** (`SessionStore.intakeGroups(for:)`, which sorts the
  swarm records per project). Not measured; measure it with many projects and swarms before adding more to it.
- **Mobile3 was locked at deploy**: the Release build is installed but did not relaunch.
- **The full app suite ran on this Mac**, because m3 (100.99.221.108) has been offline since 2026-12-08.
  12 tests fail on master too: `RouteShimShellTests` (5), `IntakeThreadServiceTests` (2, "starts the thread
  runner" sees it started twice) and `CanvasAttachmentGuiTests.testTheAttachmentViewThroughEveryModeWithRealClicks`.
  `NeedProbeRunnerTests`, `PortForwarderTests` and `OpenCodeRuntimeTests` each failed once and passed on a rerun.

## Claude's framed /chrome panel on the phone (2026-12-14)
- **A panel with no rows gets no card.** The browser picker with no browser connected ("No browsers are
  connected", hint `esc to go back` only) has nothing to select, so the phone cannot close it, and
  `flightdeck abort` returns `abort_disabled` on it. It needs a dismiss-only card (Escape) or abort support.
- **The `Install Chrome extension` state of `/chrome` is not captured.** The two captures are the browser picker
  (`chrome-panel-346`) and the top level (`chrome-panel-menu-346`).
- **Escape on a panel is unit-tested only.** `flightdeck answer` refuses `deny` for a question card, so closing a
  panel was never driven live. No panel card was answered from a physical phone; `flightdeck answer` uses the same
  route.
- **The phone's lost-message report came 2h25m late.** `LostMessageDetector` (FleetKit) reported the Anchor
  Robotics `neverApplied` at 23:36:04Z for a prompt typed at 21:11:04Z. Check whether the detector runs only while
  the phone app is in the foreground, or whether its `neverApplied` deadline is wrong. Observed by session 915,
  not investigated.
- **Release swaps came up suspended twice** on 2026-12-13 (process state `T`); `kill -CONT` fixed each.
- **Full gate on this Mac before the merge** (m3 still offline): 9232 tests, failing as recorded on master
  (`RouteShimShellTests` ×9, `IntakeThreadServiceTests` ×2, `ProviderSandboxTests.testOpenCannotLaunchAnApp`,
  `CanvasAttachmentGuiTests.testTheAttachmentViewThroughEveryModeWithRealClicks`), plus
  `ProjectViewPlanScrollLiveTests.testTheSameLineAtANewWidth`, which passed alone (6/6): flaky under the sharded load.

## Phone timeline: long press selects text in place (2026-12-14)
- **Scroll cost is not measured.** Every block is now a `UITextView` (`SelectableProseView`); a tool card has two,
  a table one per visible cell. Profile a long session's scroll on a device (hitches, `sizeThatFits` time) before
  adding more.
- **A selection stops at each block's edge.** Prose, code, list, quote and table cell are separate text views, so
  one drag cannot select across them. Copy Message in the edit menu covers the whole message.
- **On-device check owed:** docs/MOBILE.md items 40 and 53 (long press in each block kind, no lift, a tool-card
  tap still opens its detail). Covered on the simulator by `TimelineSelectionUITests`, not on a phone.
- **The plan reader is unchanged**: its table cells still use `Text` with `.textSelection`, which lifts into a menu.
- **Desktop swap not done by this closeout.** The only desktop change since the 06:49 swap is b94547811 (fc
  re-estimate), committed 22:20 by another live session; FC Stalls / FC Task Flow / Keyboard Shortcuts were busy
  and the checkout held their uncommitted desktop edits, so a swap from here risked clobbering theirs.

## Sidebar projects and intake groups slide (2026-12-15)
- **The slide has not been watched in the installed app.** `9ae3851e0` is installed (swap at 13:47). The evidence is
  `SidebarDisclosureAnimationTests` on macOS 26 and, after that commit's message was written, on macOS 15.7.2 too,
  plus a standalone rig. Look at a real toggle with many sessions open.
- **Some changes still jump.** Only a toggle made in the sidebar slides. One from the phone, a tab opened in a
  collapsed project, and an intake with sessions in two projects (both its groups change at once) do not.
- **hostd was not rebuilt.** FleetKit changed, but none of the files that the Linux host compiles did
  (`Packages/HostDaemonLinux/Sources/PairingCore`).
- **The installed app has uncommitted index code in it.** The swap was built with another session's edits to
  `Packages/FlightIndex/src/guard.rs` in the checkout.
- **Full gate on the UI-test Mac:** 3031 logic tests passed; of 9846 app tests, only the two
  `IntakeThreadServiceTests` recorded above on master failed (the runner is started twice). They are still open.

## A closed project is one line: what is left (2026-12-16)
- **Not yet seen on a real phone or in the installed app.** Both were installed at 18:31. The evidence is the simulator
  (`IntakeGroupsUITests.testAClosedProjectIsOneLine`, iOS 26.5) and offscreen renders of the Mac's header. Look at a
  tap that opens a project on the phone: its header is now a `Menu` with a primary action, and the harness has no Mac
  to answer the toggle.
- **An archived intake's finished agents can count as unread on the phone.** The wire stamps tabs only for listed
  intakes (`WireIntakeSummary.sessions`); the Mac reads the tab's own stamp.
- **`AgentLoginProxyTests.testManyLargeBodiesToAStalledUpstreamStayBounded` crashed the logic lane once**, with this
  Mac's load average near 95. The class passed alone straight after.
  **Its "threads stay bounded" failures (+65, +81 against 40) were the test's own threads (2026-12-20):** it counted its
  64 client threads and its sampler. The proxy had 16, its cap. On a busy Mac the 48 clients over the cap are not yet
  turned away when a sample is taken, so up to all 64 were counted. The test now leaves out the threads it starts, and
  the limit stays 40. With a cap of 64 it fails (+71).
- **`ScrollBodyCostTests.testASessionUpdateTheListDoesNotDrawDoesNotReDiffTheConversation` is worse on master**: 20
  re-diffs for 20 updates, where the note above says 2.
- **hostd was not rebuilt.** FleetKit changed, but no file the Linux host compiles did.

## Bookmarks: what is left (2026-12-16)
- **The first scan reads two weeks of transcripts**: 13 s in a Debug build on 13,079 replies, at utility priority, once.
  Settings → Tools takes the same scan when its Bookmarks section is scrolled to. In the installed Release the list was complete
  within 28 s of launch.
- **A tab another agent drives with `flightdeck send` looks like the person's**: the text is typed as theirs, so its
  documents are bookmarked.
- **Mermaid fences show as code** in the Mac's bookmark reader; the phone and the plan editor draw them.
- **A page's `../` assets are not in its saved copy**, only files beside or below it.
- **The screens are not yet used by hand.** The evidence for the list, the Margins control, the Bookmarks section of
  Settings → Tools and the phone is offscreen and simulator renders; swipes and Quick Look are unseen. `flightdeck bookmark`
  was run against the installed app on 2026-12-17. The phone was locked at each install, so it has not been relaunched.
- **`flightdeck bookmark add` on a listed file ignores `--title` and `--keep`**, and no verb renames or keeps one.
- **`flightdeck bookmark remove` needs full control scope** where `add` needs only the tab's own.
- **The logic lane fails under load** (2026-12-17, load average near 200): `HookStateTests` (git's 2 s limit),
  `AgentLoginProxyTests.testManyLargeBodiesToAStalledUpstreamStayBounded` and
  `ThreadRunnerTests.testRunnerSurvivesAppAndResumesCursor` failed once and passed on a rerun. The two
  `IntakeThreadServiceTests` recorded above still fail on master.
- **hostd was not rebuilt.** FleetKit changed, but no file the Linux host compiles did.

## Two IntakeThreadServiceTests fail on master (2026-12-19)

- `testInReviewAFailedJobWithRunsLeftStartsTheThreadRunner` and `testInReviewASuggestedJobStartsTheThreadRunner` fail on
  master 42fc397b9 itself, on both Macs: at line 628 the session id appears twice where the test expects it once. The
  cause is unknown; no branch of Flight Control parallel intakes touched them.

## Phase 3 final gate: what is left (2026-12-19)

- **`ScrollbackPagingTests.testHistoryLandsAboveAReaderPartWayDown` and its sibling with the 2 s wait fail under load.**
  Each waits a fixed 2 to 3 s; on a heavily loaded Mac they failed in 2 of 8 runs on the branch and 2 of 8 on master.
  Fix: wait for the condition, not for a time.
- **`BookmarksScreenTests` failed in 2 of 11 runs on the branch and 0 of 9 on master**: the client got bytes that are not
  TLS from its own test port, before any app data. The branch changes no TLS, listener or connect code. The cause is not
  proven; both listeners allow local endpoint reuse, which is the first thing to rule out.
- **`BugReportVocabulary.symbol` keeps a name whose pieces are all shorter than 3 characters**, so a name such as `x1y2z3`
  or `Q3` stays readable in a hang's stack line, where the image and the function belong. On master since before this
  branch; it makes `BugReportClosedWorldTests` fail at times. Smallest fix: drop the allowance for short pieces and list
  the real ones.
- **`scripts/swap-release.sh` ends a landing's test run.** The tests start in their own session but stay a direct child
  of the app, and the script ends every descendant by parent pid (SIGTERM, then SIGKILL). The run writes no result, so
  the landing counts it as cut off, not failed, and starts it again from the beginning; the second cut-off in one landing
  halts it. Read from the code, not seen. Cost: the run's time, and the one allowed cut-off. Fix: the script leaves the
  test session alone. Until then, check that no landing is testing before an install ("Before arming a swap").
- **Flight Deck logs refused and released file locks, but not the taking of one.**
- **The end-to-end proofs do not cover an archived intake whose still running swarm takes the reopened task** (the landing
  then says that it waits for the fix). Only the other order is tested.

## Logic tests that failed once under load (2026-12-20)

Three logic tests failed in one whole run on c80cfdadb and passed alone and in every later whole lane, with no change to
the code under them. The cause of none is proven.

- **`HookShapeTests.testAHookInFlightSurvivesRemove`** (`1` where `0`): the hook that is in flight sleeps 1 s, and the
  remove must finish inside that window. The time the remove took is not logged. Fix: log it, or hold the hook until the
  test has removed.
- **`AgentContainerIntegrationTests.testTheTurnsContainersStopWhenFlightDecksHeartbeatStopsEvenWithThePidsUsedUp`**
  (181 s against the limit of 70): its wait loop makes two Docker calls a second, and 181 s over at most 120 rounds means
  each round took 1.5 s or more, so Docker answered slowly. Both "stopped itself" asserts passed. A slow watchdog is not
  ruled out.
- **`AgentContainerIntegrationTests.testCodexsProxyPassesOnlyTheGETRoutingCheckAmongWhamPaths`** (`the turn's login proxy
  didn't start`): the error is thrown by three different steps (the proxy's `docker run`, the wait for its CA file, the
  network connect) and does not say which. Fix: name the step.
- **Other container tests may wait a fixed time, as the decoy-login test did** until 301ccb6c3 (the agent's command was a
  `sleep 15` and the searches began after a pause, so a slow Docker found the container gone). Look for a fixed sleep in
  a command whose container the test then inspects; let the agent wait for a file, as that test now does.

## Container tests fail when Docker has no free subnet (2026-12-20)

In the full gate on f13f27da7, 6 of the 3375 logic tests failed, all in `AgentContainerIntegrationTests`. Docker's address
pool on this Mac (OrbStack, 30 subnets) had none free. With four networks removed the same six passed, with no code change.
Each agent turn needs two networks, so a real turn on a Mac in this state cannot start either.

- **The error does not say why.** `AgentContainer.swift` throws `could not make the turn's network` for the network create
  and the inspect alike, and drops Docker's own message. Fix: add Docker's stderr to the error.
- **Two tests leave networks behind when they throw.** `testALongTurnKeepsItsSessionWhileAnotherLaunchSweeps` and
  `testTwoOverlappingTurnsEachKeepTheirOwnTranscript` call `cleanup()` at the end of the body, so when a later turn throws,
  the first turn's two networks stay and the shortage gets worse. Fix: `addTeardownBlock` for each turn as it is made.
- **The pool is still nearly full.** Most of the subnets belong to other projects' networks, some with no container. They
  were left alone; removing them is the owner's choice.

## Phone question fix: what is left (2026-12-21)

- **Not tried on a real phone or the live app.** The fix in 81e44d7d9 is proven by unit tests only. The card blink on
  the wire is inferred (159 of 810 answered questions had 8+ records behind them), not observed: no log records a
  `noPrompt` sent for an open call. Check by answering a multi-question set while a subagent writes.
- **An answer edge later than 5s still retires the next dialog** (about 1 in 25 phone answers). A fix that keys the
  retire on the answered call's id, not on a status edge, would close it.
- **Two tests failed once under load (~20) in the full gate and passed alone:**
  `HookShapeTests.testAnOldRunnerThatDoesNotFinishKeepsItsOrig` (IntakeKit, races a 3s sleep) and
  `CloudWiringTests.testASnapshotWithCloudShowsTheIconAndACloudEventTogglesIt` (iOS, 3 assertions).
- **On the phone since 2026-12-23**, with master 68d6f17f0.

## Release label fix: what is left (2026-12-22)

- **Installed 2026-12-22 16:26:** the release swap of master 613c41895 carries the fix.
- **`IntakeServiceReviewEditTests.testReviewETAOn150TasksTakesUnderFiveMilliseconds` failed once** (6.4 ms
  against 5 ms) in the app-hosted gate, in code the fix does not touch. The UI-test Mac was unreachable for a
  rerun. Run it alone there to see if it is load or a real regression.
- **ShadowGraph's br error text is still the first line of stdout.** BeadWriter now reports br's JSON
  `error.message`; ShadowGraph should use `BeadWriter.failureReason` too.
- **Xcode has no Apple ID signed in on this Mac; phone deploys work without it for now.** On 2026-12-22 and 2026-12-23
  `deploy-phone.sh --release` failed with "No Accounts" because Xcode's copy of the provisioning profile was gone. On 2026-12-23
  the team wildcard profile (`1059cf94`, expires 2027-10-09) was copied from the last Release build's `embedded.mobileprovision`
  to `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`, and the deploy of master 68d6f17f0 passed, relaunch included.
  A new device, a new capability or a TestFlight upload may still need the sign-in (Xcode → Settings → Accounts).

## Switch-account resume fix: what is left (2026-12-22)

- **Not tried with a real switch.** 613c41895 is proven by unit tests only. Check it by switching a tab whose last turn
  died on a spent or refused account: "Keep going. Your last turn stopped on an API error…" should be typed into the
  resumed agent by itself.
- **A turn the person stopped with Escape is not continued.** Only a turn that failed, or that the switch itself cut
  short, is. That is deliberate; change it only if people stop a turn in order to switch.
- **`IntakeArgumentsTests.testEveryFlightControlVerbHasAPageWithinEightyColumns` fails on master** since 3f2dc3ab4: the
  summary of `flightdeck intake retry` ("re-run what halted planning, or finish a partial release") makes lines of 82
  and 84 columns. Fix: shorten the summary by 4 characters or more.
- **Eight tests failed once in a full gate and passed when their classes ran alone:** `ReaperTests` (the four link-lost
  cases), `InfraServiceTests.testConcurrentUpsOfOneNameRefuseTheSecond` and
  `PlanningRenderTests.testASeatBeatRedrawsTheLiveCardAlone` in the app-hosted lane, and
  `CutoverPlanTests.testAnOldRunnerThatRunsSomethingElseIsLeft` (a 2 s `git ls-files` limit) and
  `CommandRunnerTests.testTermIgnoringHolderIsKilled` (32 s against 5 s) in the logic lane, this one on a loaded Mac.
  `testReviewETAOn150TasksTakesUnderFiveMilliseconds` (above) failed again at 6.3 ms and also passed alone.
- **A stopped `test-unit.sh` leaves its run going on the UI-test Mac.** Killing the local side ended only the ssh client:
  the remote shards ran on and kept `.lock`. Fix: have the remote side stop its shards when its connection closes.
