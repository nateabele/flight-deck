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
- [ ] Unverified. Stopping a round while a seat runs leaves no `flightdeck-agent-*` container in `docker ps -a` and no `flightdeck-agent-*-net` in `docker network ls`.
- [ ] Unverified. Force-quitting Flight Deck during a thread turn: within a minute `docker ps` shows no `flightdeck-agent-*` container (security round 1, F-5).
- [ ] Unverified. A claude, codex and grok thread each answer in a container (security round 1: through the login proxy), and a gemini thread is refused with "can't go through Flight Deck's login proxy".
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

- [ ] Unverified. A plan's visual block is a card the right shape before its picture arrives, then shows the snapshot with a filmstrip of states.
- [ ] Unverified. Tapping the card opens the full-screen viewer; switching state and size works with the phone offline from the internet.
- [ ] Unverified. A comp whose export has JavaScript (buttons, tabs, a clickable flow) responds to taps in the phone viewer, and a comp that tries to load anything from the internet shows without it.
- [ ] Unverified. A second open of the same visual draws from the cache at once.
- [ ] Unverified. Against a Mac without visuals, the block reads as plain text and nothing is fetched.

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
