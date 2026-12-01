# Flight Control planning v2 checklist

Agents cannot drive the GUI. A person runs these on a real Mac and phone. Every entry is
unverified until someone has run it and written the date beside it.

## P0: structured questions

### Mac

- [ ] Unverified. A new intake asks choice questions, not only typed ones.
- [ ] Unverified. The recommended option is already selected.
- [ ] Unverified. "Other…" lets you type an answer that is not in the list.
- [ ] Unverified. ⌘↩ sends the answers.
- [ ] Unverified. A legacy intake (saved before P0) with an open round can still be answered.

### Phone

- [ ] Unverified. The form appears for an intake that needs answers.
- [ ] Unverified. Send shows "Sending…", then the next stage appears.
- [ ] Unverified. Answer on the Mac first, then send from the phone. The phone shows "These questions were answered or replaced." and then shows what the intake does next (new questions or the fidelity).
- [ ] Unverified. Choose some answers, force quit the app, and open the intake again. The answers you chose are still selected.
- [ ] Unverified. Against a Mac without this feature, the phone still says "Answer on your Mac for now".

## P1: ask threads

Every item is unverified until the maintainer checks it in the GUI.

### Mac

- [ ] Unverified. Select a passage and press ✦ Ask (last on the selection toolbar). The panel opens on a new thread anchored there, composer focused. With no selection, the thread is on the whole plan.
- [ ] Unverified. The selection toolbar no longer offers the Question note kind; old Question notes still show.
- [ ] Unverified. ⌘↩ sends. The card and panel show live activity ("reading §3…", "thinking"), then the reply with citation chips that open what they name.
- [ ] Unverified. ⌘⇧↩ sends and resolves. A resolved thread moves to Resolved and refuses a message until Reopen.
- [ ] Unverified. ⌘[ and ⌘] move between threads while the panel has focus.
- [ ] Unverified. A proposed diff reads in place as prose with a green bar; hover shows the old text struck through with ✓ ✗ Edit ✦.
- [ ] Unverified. ✓ changes the plan as a human edit; the diff goes away. ✗ leaves the plan as it was.
- [ ] Unverified. Edit, change the words, Accept edited: the plan keeps your words. Edit then Cancel: the passage is as before. Edit then ⌘Z: the strip goes away.
- [ ] Unverified. The auto-accept switch applies the next diff without asking.
- [ ] Unverified. A grok or OpenCode thread's header no longer says "reads files only" (wave 2 stream C: every agent has a shell inside the agent sandbox).
- [ ] Unverified. A grok or OpenCode thread answers a question that needs `git log` (it runs the command in its sandboxed shell).
- [ ] Unverified. A thread, a round and triage still run end to end on each agent with the agent sandbox on (stream C), and a Mac without `/usr/bin/sandbox-exec` shows the seat or turn refused with "never runs unconfined".
- [ ] Unverified. On a Mac with OrbStack, the first planning turn after install starts the agent image build (`~/Library/Application Support/Flight Deck/agent-image/build.log` grows), that turn fails with "Flight Deck is building its agent container image … try again when it finishes", the thread header shows "Preparing the agent image… N%" rising, and a turn after the build answers with the thread header saying "in a container" (wave 2 stream F).
- [ ] Unverified. With OrbStack installed but quit, a thread turn fails with "Docker or OrbStack is installed but not answering: start it, then try again" (it never runs sandboxed). On a Mac with no Docker or OrbStack, a turn answers and its header says "sandboxed".
- [ ] Unverified. On macOS 26, with the agent VM's pins published, the first planning turn after install starts the agent VM's download: the turn fails with "Preparing the agent VM … Try again when it finishes", the thread header shows "Preparing the agent VM: downloading the Linux kernel… N%" (then the VM's init, the agent image, unpacking) rising, with a "Linux kernel 6.18.5 (GPL-2.0) source" link beside it, and `~/Library/Application Support/Flight Deck/agent-vm/ready.json` appears when it is done (wave 2 stream H).
- [ ] Unverified. On macOS 26, a thread turn after the VM's download answers and the thread header says "in a VM"; its help says the agent ran in a Linux virtual machine with no network but Flight Deck's login proxy.
- [ ] Unverified. With Ollama (and Headroom) running and the opencode config's `ollama` provider spelled `baseURL`, an opencode planning turn on a local model (e.g. `ollama/qwen3-coder:32k`) answers, its header saying "in a VM" (or "in a container" / "sandboxed"); with Ollama stopped the turn fails with "OpenCode's local model can't be used: the local model at http://localhost:8787/v1 … is not answering", and with the key still spelled `_baseURL` it fails naming `_baseURL` (wave 2 stream I).
- [ ] Unverified. The kernel source link in the thread header and the one in Settings → Agents ("Planning agents run in a Linux VM … GPL-2.0: source") both open `docs/agent-vm-kernel-source.md`.
- [ ] Unverified. On a Mac with neither the agent VM nor Docker or OrbStack, a planning turn answers and the thread header says "sandboxed", its help naming why (no container runtime installed) (stream H keeps F's fallback).
- [ ] Unverified. Force-quitting Flight Deck during a VM thread turn leaves no `com.apple.Virtualization.VirtualMachine` process, and the next launch removes `agent-vm/turns/fdvm-*.ext4`.
- [ ] Unverified. Stopping a round while a seat runs leaves no `flightdeck-agent-*` container in `docker ps -a` and no `flightdeck-agent-*-net` in `docker network ls`.
- [ ] Unverified. Force-quitting Flight Deck during a thread turn: within a minute `docker ps` shows no `flightdeck-agent-*` container (security round 1, F-5).
- [ ] Unverified. A claude, a codex and a grok thread each answer in a container (through the login proxy; codex with only its `wham/accounts/check` routing check let through, F-R18), and a gemini thread is refused with "can't go through Flight Deck's login proxy".
- [ ] Unverified. Notes the agent made show "✦ from thread …" and can be withdrawn.
- [ ] Unverified. Quit Flight Deck mid-turn and relaunch: the reply arrives, and no turn runs twice.
- [ ] Unverified. After a round lands, the thread shows "Now reading <round>", and a diff whose passage the round rewrote is stale with Re-propose.
- [ ] Unverified. The next round after an accepted diff keeps the change (its prompt carries the thread's decision).
- [ ] Unverified. A Send of structured answers that the Mac refuses shows why under the form.

### Phone

- [ ] Unverified. Ask in the reader's selection menu opens a thread screen; the reply arrives while it is open.
- [ ] Unverified. A pending diff shows as a green bar beside the proposed text, in the plan's serif. Tapping shows the old text struck through, with Accept and ✗.
- [ ] Unverified. A stale diff is a tinted card under its passage.
- [ ] Unverified. An unsent note and an unsent ask both sit full width under their passage.
- [ ] Unverified. The fleet row shows a "needs you" count for a thread waiting on you.
- [ ] Unverified. A grok or OpenCode thread no longer says "reads files only" (stream C).
- [ ] Unverified. Pop the intake screen while answers are "Sending…", let the Mac move on, push it again: it is not stuck on "Sending…".
- [ ] Unverified. Against a Mac without threads, the reader offers no Ask.
- [ ] Unverified. ✓ a diff on the phone: the Mac's plan editor shows the new words, and typing there afterwards keeps them.
- [ ] Unverified. Send an ask with the Mac unreachable, wait over a minute, reconnect and tap Retry: only one thread opens and one turn runs.

## P2a: visual blocks

Every item is unverified until the maintainer checks it in the GUI. V4b's items (Find inside a
block, snapshot timing, the shared render host, edit marks on hidden lines, and the phone's
alternate files) are merged and listed below with the rest.

### Mac

- [ ] Unverified. A plan with an ```` ```fd-visual id=… ```` block shows the diagram inline, full width, with its title, kind chip, and states and sizes controls when it has more than one.
- [ ] Unverified. Switching the size redraws the diagram at that size (`VisualSizeUITests` covers the click).
- [ ] Unverified. A block whose id has no stored revision shows a quiet "missing visual" placeholder of fixed height; the text below it does not move.
- [ ] Unverified. Typing just above or below a block, or deleting its fence, never leaves the block painted over text.
- [ ] Unverified. A Mermaid source that fails to parse shows Mermaid's error text in the block.
- [ ] Unverified. Scrolling a plan with several diagrams keeps at most three live; the rest show their snapshots.
- [ ] Unverified. An older checkpoint shows its visuals as that checkpoint recorded them.
- [ ] Unverified. VoiceOver reaches a block and its size control.
- [ ] Unverified. Release on a plan with visuals: the sheet lists the files under `docs/plans/<slug>/`, any it removes, and the commit "docs: plan <slug> for release".
- [ ] Unverified. After release, `git log -1` in the project is that commit and holds only `docs/plans/<slug>/`; your own uncommitted edits elsewhere are still uncommitted.
- [ ] Unverified. A task released from a plan with a cited visual has a "Fidelity references" section naming `docs/plans/<slug>/visuals/<id>/`.
- [ ] Unverified. With an uncommitted change inside the plan's own `docs/plans/<slug>/`, Release is refused with that folder named, and no task is written.
- [ ] Unverified. Releasing a plan with no visuals still commits `docs/plans/<slug>/plan.md`; releasing it again unchanged makes no second commit.
- [ ] Unverified. A plan naming a visual with nothing stored is refused at Release with the visual's id named.

### Phone

- [ ] Unverified. A plan's visual block is a card the right shape before anything arrives, shows a placeholder with its title and a spinner, then runs live: a diagram drawn by Mermaid, a comp's page. No card ever shows a still picture.
- [ ] Unverified. The card's state and size chips change the live card; picking an alternate in the filmstrip runs it in the card.
- [ ] Unverified. In the full-screen viewer a diagram pinches up to 8× and pans.
- [ ] Unverified. Scrolling a plan with eight visuals is smooth on a real phone, and a card that comes back on screen goes live again.
- [ ] Unverified. Tapping the card opens the full-screen viewer; switching state and size works with the phone offline from the internet.
- [ ] Unverified. A comp whose export has JavaScript (buttons, tabs, a clickable flow) responds to taps in the phone viewer, and a comp that tries to load anything from the internet shows without it.
- [ ] Unverified. A second open of the same visual draws from the cache at once.
- [ ] Unverified. Against a Mac without visuals, the block reads as plain text and nothing is fetched.

## P2b: canvas comps

Blocked until the canvas's atomic stream: agents make no comps (W2A-17), so no thread or round can make the comp these need. Until then, only the human edit and comment items can be checked, on a comp made before the gate.

Needs a real Mac with Canvas on (Settings → Devices), an intake with a comp, and a paired phone.

### Mac

- [ ] Unverified. A comp block shows the comp's picture, then, on screen, the live comp read-only at its revision, with View / ✎ Edit text / Comment in the header.
- [ ] Unverified. The block's state and size switches change the live comp's screen and viewport, with no engine command in read-only.
- [ ] Unverified. ✎ Edit text: clicking an element and Replace changes only its text; "Save as <visual>-r<n+1>" saves, and a moment later the block shows the new revision as ★, made by you.
- [ ] Unverified. A saved edit with Flight Deck's canvas then turned off leaves the block on the old revision (the job records why).
- [ ] Unverified. Comment: clicking an element and Comment adds a canvas comment; the revision's `pins.json` in the intake folder lists it.
- [ ] Unverified. "Send comments" from the comp's canvas appears in the comp's thread as one message, opening a thread on the visual when it has none; sending again after a restart adds nothing.
- [ ] Unverified. A comp flow with several screens shows a storyboard strip, one tile per screen in order; a tile shows that screen.
- [ ] Unverified. With Canvas off, a comp block shows its stored snapshots and never mounts.
- [ ] Unverified. Release of a plan with a comp commits `visuals/<id>/export/` (open the entry page in a browser), the snapshots and `pins.json`, with the canvas off.
- [ ] Unverified. A thread asked for a comp says the kind is unavailable: "comps from agents arrive with the canvas's atomic stream" (W2A-17). Its "open Flight Deck to make comps" check returns with the atomic stream.

### Phone

- [ ] Unverified. Tapping a comp opens its page live (not a picture); switching state and size opens that screen at that size, offline from the internet.

### Phone: interactive comps (wave 2 player)

Blocked until the canvas's atomic stream (W2A-17: agents make no comps); the canvas player has merged (`integrate/canvas-player-3`). Needs a build that has the canvas player (`flightdeck canvas --help` lists `--player`) and a comp made after it, with at least two screens joined by a `navigate` control.

- [ ] Unverified. The comp's card shows the comp at its first screen, live, and a tap on the card opens the viewer (the card's own controls do not respond).
- [ ] Unverified. In the viewer, tapping a button, list row or segment that names another screen switches to that screen at once, with no reload flash.
- [ ] Unverified. A text field in the viewer takes typing from the phone's keyboard, and a toggle flips; reopening the comp resets them.
- [ ] Unverified. The View menu's state switch moves the running comp to that screen; the size switch redraws it at that size (desktop is the full width).
- [ ] Unverified. A comp with an HTML block (ManagedHTML) shows that block's content in the viewer.
- [ ] Unverified. A comp made before the player still opens its static page live, and its state and size switches still work.
- [ ] Unverified. All of the above work with the phone offline from the internet, after the comp has opened once.

## P3 core: visual providers

Needs a real Mac. Settings → Flight Control → Providers, a repo with `.flightdeck/visual-providers/`, a terminal and Codex.

### Settings pane

- [ ] Unverified. The Providers section lists bundled, user and repo providers, each with a name, a source caption and a switch.
- [ ] Unverified. With no providers, the pane says "No providers found."
- [ ] Unverified. A repo provider with a generator shows an orange "needs approval" line and an Approve button.
- [ ] Unverified. A provider that needs a newer Flight Deck (contract 2) shows that in orange and has no Approve.
- [ ] Unverified. A broken provider shows its reason, and the provider it would have replaced still shows.
- [ ] Unverified. The same id in a repo and in the user folder gives two rows. Turning one off leaves the other on.
- [ ] Unverified. The switch survives a relaunch. `defaults read` shows `visualProviders.disabled.v2` with `<source>:<id>` entries.
- [ ] Unverified. A Mac that had `visualProviders.disabled.v1` set keeps those providers off after the upgrade.
- [ ] Unverified. The pane looks right in light and dark.

### Approve

- [ ] Unverified. Approve on a repo generator provider changes the line to approved.
- [ ] Unverified. Edit any file in that provider folder. The row asks for approval again.
- [ ] Unverified. `chmod u+x` on the generator asks again.
- [ ] Unverified. Edit the folder while the pane is open, then press Approve. Approve refuses and the row refreshes.
- [ ] Unverified. A data-only repo provider needs no approval.

### Move damaged file aside

- [ ] Unverified. Put junk in `provider-trust.json`. The pane shows a banner, the Approve buttons are gone and "Move damaged file aside" shows.
- [ ] Unverified. Press "Move damaged file aside". The file is renamed, the banner goes, and Approve works again. Old approvals are gone.

### `provider check`

- [ ] Unverified. `flightdeck provider check DIR` on a good provider exits 0 and prints "generator not run (pass --run-samples to try it in the sandbox)".
- [ ] Unverified. A provider with a missing instructions file, a missing `entry` or a bad kind exits 1 with a line number.
- [ ] Unverified. A bad usage (no directory) exits 2.
- [ ] Unverified. With `--run-samples`, the argv prints first, then the generator runs on `samples/<kind>/`. Its output is checked. Exit 0 on a good sample.
- [ ] Unverified. With `--run-samples`, a generator that exits non-zero, times out, writes over 10 MB or tries the network makes `check` exit 1 with the reason.
- [ ] Unverified. A generator cannot read `~/.ssh` and cannot write outside its folders.

### Skill

- [ ] Unverified. `visual-provider` is installed in `~/.codex/skills/` after Codex support starts, with `SKILL.md` and `templates/`.
- [ ] Unverified. A Codex session lists the skill.
- [ ] Unverified. Edit the installed `SKILL.md`. A refresh leaves it alone. Delete the edit and it refreshes.
- [ ] Unverified. `git init` inside the installed folder freezes it.
- [ ] Unverified. `delegate` and `peer-messaging` still install and work as before.
- [ ] Unverified. A Claude session loads `visual-provider` from the bundled plugin.
- [ ] Unverified. A gemini round seat or thread turn shows "can't be a planning agent yet" with "Pick another agent for this slot.", and a gemini triage agent shows the same reason.
- [ ] Unverified. A seat whose account signs in only with an API key pauses naming the key (never its value) and the CLI's own login.


## Wave 2, stream A: agents make visuals

Needs a real Mac with claude signed in, a shaping intake on a repo, and the phone paired. Each item is unverified until checked in the GUI.

### Thread visuals (Mac)

- [ ] Unverified. In an ask thread on a claude agent, "draw the pairing handshake as a sequence diagram" ends the turn with a `makeVisual` row, and a dashed "Generating… · Sequence" block appears in the plan after the anchored paragraph.
- [ ] Unverified. Within about a minute the block becomes the diagram, with its title, ★ Sequence chip and the source the agent wrote in `visuals/<id>/r1/diagram.mmd`.
- [ ] Unverified. The same request in a thread on a codex, grok, gemini or OpenCode agent is refused in the thread: "this agent can't make visuals". No block appears.
- [ ] Unverified. In a thread on a plan that has a diagram, "what does the retry path in this diagram do?" gets an answer that quotes the diagram's source (the agent read `visuals/<id>/r<n>/diagram.mmd`, in a container and, on a Mac with no Docker or OrbStack, in the sandbox; final review W-3).
- [ ] Unverified. An agent that writes a diagram loading a CDN is told why, retries twice, and then the block says "Couldn't make this visual" in red with the reason.
- [ ] Unverified. ✦ Ask on a block opens the block's thread (or a new one anchored to the visual).
- [ ] Unverified. "＋ Another view…" opens the block's thread with "Make another view of the visual <id> (addAlternate), showing " in the composer; sending it adds a dashed "Generating…" tile to the filmstrip, then the new representation.
- [ ] Unverified. Compare on a block with an alternate, then Make primary: the ★ moves to it after a moment, the old primary stays in the filmstrip, and a relaunch keeps it.
- [ ] Unverified. A hand-written SVG visual (`diagram.svg`) shows as a picture in the block, and its snapshot appears on the phone.
- [ ] Unverified. A newly made revision gets `snapshot@default-default.png` within a few seconds while the app is open; quit the app, make one from a round, reopen: the snapshot appears on the first tick.

### Round visuals (Mac)

- [ ] Unverified. Triage on an intent with a flow and a protocol asks no question about visuals (no "Which visuals should Flight Control make?").
- [ ] Unverified. A visual of any kind requested by a round's integrator is made with no click and no approval: the placeholder shows "Generating…" and then the diagram.
- [ ] Unverified. A visual whose job failed shows "Couldn't make this visual" with the reason, is tried again on the next runner start (at most twice more), and then stays failed.
- [ ] Unverified. A round-proposed alternate appears in the filmstrip with the amber outline and its reason.
- [ ] Unverified. A round whose integrator removes a visual block pauses with "the integrator removed the visual block <id>; a round may not delete a visual".
- [ ] Unverified. The round card's note lists any visual request it refused, and "Read the visuals as source only" for a codex reviewer.

### Phone

- [ ] Unverified. A diagram made in a Mac thread shows on the phone's plan reader as its snapshot, and opens full screen.

### `provider check`

- [ ] Unverified. `flightdeck provider check` on `Contents/Resources/VisualProviders/fd.diagram.mermaid` and `fd.diagram.svg` exits 0.
- [ ] Unverified. `flightdeck provider check DIR --sample` makes one sample per kind with Haiku, prints "sample <kind>: ok, made …" for each and "samples: N made, 0 failed", and exits 0.
- [ ] Unverified. In review, a plan with a placeholder never made shows the refusal naming it, with "Release without them" and "Keep them as notes"; each releases.
- [ ] Unverified. In review, a visual still to make (a job an older version left suggested, or a failed one with runs left) is made on its own: the block goes to "Generating…", then the diagram, without leaving review.
- [ ] Unverified. In review, with a visual whose job failed, release's refusal says "`<id>` failed: <reason>".
- [ ] Unverified. A block on screen turns from "Generating…" to the diagram when its job ends, with no click.
- [ ] Unverified. Make primary after the last round moves the ★ on the Mac and the phone, and release exports that revision.

## Architecture view

Plan architecture view (`docs/superpowers/specs/2026-11-12-plan-architecture-view-design.md`). Render tests drew the viewer, the inspector section and the phone reader; nothing below was driven by hand.

### Mac, inline in the plan

- [ ] Unverified. A plan with an `fd-arch` block shows the viewer in place of the block's source, packages and modules open and symbols closed, closed rows showing `+3 −2 ●1` counts at the right edge.
- [ ] Unverified. Clicking a triangle opens or closes a row, ⌥-click opens or closes its whole branch, and a double click on a row toggles it. The plan below the block moves down and up with it, with no gap or overlap.
- [ ] Unverified. Typing in the Filter field narrows the tree to matches and their ancestors, highlights the matched text, and updates the tally; a nonsense word says `Nothing matches "…"` and "Clear the filter" restores the tree.
- [ ] Unverified. The Added, Removed, Modified and Moved chips each narrow the tree and combine; ⌥⌘→ and ⌥⌘← expand and collapse everything while the viewer has focus.
- [ ] Unverified. Putting the caret in the block shows its plain source, which can be edited; leaving it draws the viewer again with the edit. Find in the plan finds text inside the block.
- [ ] Unverified. A task chip (`T-4`) on a row selects that task in the inspector.
- [ ] Unverified. The green and red look a touch softer than the rest of the app's, in light and in dark mode.

### Mac, task inspector

- [ ] Unverified. With a task selected in a plan that has a block, the inspector shows "Architecture" after the description with "This task | Whole plan", on "This task" showing only the entries the task cites and their ancestors, all rows open and no "Architecture" title.
- [ ] Unverified. A task that cites nothing says "This task cites no entries." and "Whole plan" still shows the block. A plan with no block shows no section.
- [ ] Unverified. In "Whole plan" the task chips show and select their task.

### Phone

- [ ] Unverified. A plan reader on a Mac with this build draws the `fd-arch` block as the viewer: filter, chips, rows open and close by tap, task chips shown under the rows and doing nothing.
- [ ] Unverified. From a Mac without this build, the same fence shows as the plain code block.

## Blocked swarm tasks

Unit tests cover the form, the scan, the service and the badges; nothing below was driven by hand.

- [ ] Unverified. On the larkOS released intake, the tasks whose agents said BLOCKED: (`larkos-lg6`, `larkos-1r1`, `larkos-4jz`) show a red Blocked badge and red dot on the graph, board and outline after a relaunch.
- [ ] Unverified. Selecting one shows the Blocked section first in the inspector: the agent's line, a Reply box, Open Tab and Send.
- [ ] Unverified. Send types the reply into the agent's tab; the badge goes when the agent starts working and comes back if it blocks again.
- [ ] Unverified. A block with an `fd-blocked` form shows radio buttons, checkboxes and labelled fields; the sent prompt lists every field in order.
