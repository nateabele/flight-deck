# Agents in a linked worktree: folder trust, and the task store

Probed 2026-12-15 for Flight Control's branches per intake. Each claim is marked:

- **VERIFIED**: seen in a run of that CLI.
- **READ**: from Flight Deck's code or the CLI's own docs. Not run.
- **UNVERIFIED**: not known.

**How.** Throwaway repositories with their own `HOME` and config folders, no login and no model turn.
Each worktree was a sibling of its repository (`repo` and `repo.fc/x`), as a branch's will be.
Claude, Codex and agy ran in a pty with a dummy key and an unreachable endpoint. Grok's sign-in
comes before its trust screen, so it was asked with `grok inspect`.

## Rulings

| Agent | Trusted repository, new worktree | Recorded as trusted | For a branch's tab |
|---|---|---|---|
| Claude 2.1.347 | No trust screen (VERIFIED) | The **main checkout** (VERIFIED) | Nothing to do on the same account. Another account is asked, on a **new screen that Flight Deck cannot read**: see below |
| Codex 0.177.4 | No trust screen (VERIFIED) | The **main checkout** (VERIFIED) | Nothing to do |
| Grok 1.0.30 | Trusted, by `grok inspect` (VERIFIED). The screen itself was not seen | The **main checkout** (VERIFIED) | Nothing to do |
| agy 1.5.31 | **Asks every time** (VERIFIED) | **The worktree's own path** (VERIFIED) | Every new branch shows the screen once |

| Question | Claude, Grok, agy | Codex | OpenCode 1.18.34 |
|---|---|---|---|
| Does a command the agent runs see the tab's `BEADS_DB`? | Yes: they run in the tab's shell (READ) | **No** (VERIFIED) | **No** (VERIFIED) |
| Does `br` find the main store without it? | Yes (VERIFIED) | Yes (VERIFIED) | Yes (VERIFIED) |

So `BEADS_DB` is not needed for any agent, and no fallback is needed. But see "Codex's sandbox".

## Folder trust

**Claude.** With `projects["<repo>"].hasTrustDialogAccepted`, `repo.fc/x` and a detached
`repo.fc/_landing` opened with no screen. A plain folder in `repo.fc/` did not, so it is the
repository that counts, not the place. An untrusted repository's worktree asks, and the screen is not
the one Flight Deck knows:

```
 Accessing workspace:
 <repo>.fc/z
 Quick safety check: Is this a project you created or one you trust? (…)
 Claude Code'll be able to read, edit, and execute files here.
 Files here can run code and change settings without asking. Security guide
 This folder is part of the repository at:
 <repo>
 Saying yes trusts that whole repository, including anything added there later, and its settings can run
 commands.
 ❯ No, exit
   Yes, I trust this folder and its repository
```

A yes recorded `<repo>` only, and the main checkout then opened with no screen.

`ScreenPromptReader.trustRowLabels` has `Yes, I trust this folder`, and the match is exact (READ). It
does not know the longer label, so it reads nothing here: the tab is not shown as "waiting: folder
trust", and the carry from another account never answers. **Task 10's carry needs this label too**,
both in the reader and in `answerTrustScreensTrustedElsewhere`, which looks for the short one. The
case is an account that has not trusted the project itself, such as one a pool leases.

**Codex.** An untrusted worktree's screen says "You're in a subdirectory of a Git project. Trusting
will apply to the repository root", and a yes writes `[projects."<repo>"]`. `thread/start` in an
untrusted worktree gives a read-only sandbox, and no screen. With an explicit `sandbox` it records
the main checkout as trusted by itself.

**Grok.** `trusted_folders.toml` with `[folders."<repo>"]` made `grok inspect` in the worktree say
"Project trusted: yes", with the project's hooks loaded. An untrusted one said "no". `--trust` in that
worktree recorded `<repo>`.

**agy.** `trustedWorkspaces` in `~/.gemini/antigravity-cli/settings.json` is matched by exact path. A
trusted main checkout covers neither its worktrees nor its own subfolders, and trusting `repo.fc`
does not cover `repo.fc/w`.

**The plan's fallback does not hold for agy** (READ). Only Claude and Grok have an `AgentTrustScreen`.
agy's text channel knows the screen only to avoid typing into it, so the tab does not say "waiting:
folder trust". A swarm's prompt waits for a composer until `SwarmTiming.composerTimeout` (2 min), and
the launch then counts as failed.

## The task store

**`br where` in a worktree** names the main checkout's `.beads` (VERIFIED, br 0.6.0), with nothing
set. It does so:

- where `.beads` is tracked, so the worktree has its own `issues.jsonl` and `config.yaml`, and where
  it is ignored, so the worktree has no `.beads` at all;
- from a subfolder, and from a detached worktree;
- where the main checkout has no `beads.db` yet: it is made there, not in the worktree.

A claim made in the worktree changed main's store and main's `issues.jsonl`. The worktree stayed
clean. **One thing breaks it:** a `beads.db` in the worktree's own `.beads` wins, silently. That is the
second store the "never copied" rule prevents.

**Why Codex and OpenCode do not see the tab's variables.** Their commands run in a server that all the
account's tabs share, and have its environment. Codex takes one per thread: `thread/start` with
`config.shell_environment_policy.set.BEADS_DB` reached the command (VERIFIED). OpenCode has no such
setting that was found.

## Codex's sandbox

Seen while probing, and not in the plan. With Codex's `workspace-write` sandbox and only the checkout
writable, `br update` (VERIFIED with `command/exec`):

| Run in | Result |
|---|---|
| The main checkout | Works |
| A worktree | **Fails**: "Failed to open workspace write lock at <repo>/.beads/.write.lock: Operation not permitted" |
| A worktree, with `<repo>/.beads` in `writable_roots` | Works |

So a Codex agent on a branch in that sandbox cannot claim or close its task unless the user approves
each call. `CodexThreadOptions.addDirs` already becomes `sandbox_workspace_write.writable_roots`, so
the main `.beads` can go there. `git commit` fails in both places, as it does today: Codex keeps the
git folder read-only, even when it is named in `writable_roots`. A Codex set to full access has neither
limit. `BEADS_DB` changes nothing here.

(The probe repositories were in a temporary folder, which that sandbox lets Codex write by default. The
runs above excluded it, `excludeSlashTmp` and `excludeTmpdirEnvVar`.)

## The SwarmUITests failures

The suite was not run: the UI-test Mac is offline. What follows ran the fixture, the stub `br` and the
app's own store and swarm service without a window, in a temporary test that is not kept.

**Hand-off test: found and fixed.** With the tabs idle, the old seed lost its task within 16 s: the
agent went to "never started" and `fx-a · tests` was gone. With `turnSeen` the chip stayed for all of
the 40 s watched.

**Right-click test, empty chips: cause not proven.** What is ruled out:

- *The fixture, the launch and the chip's text.* The launch sheet's own model listed three tasks and
  could launch. Within a second two agents had claimed `fx-a` and `fx-b`, and their rows' annotations
  were `fx-a · tests` and `fx-b · tests`. They stayed until the probe ended, 10 s later.
- *The stub agent.* Driven in a pty with today's launch line and prompt, it reported its status and
  closed its task.
- *The chips emptying after a good start.* Only closed tasks take chips away that soon, and `fx-b`
  cannot close while the plain tab holds the lock on its file.

That leaves what needs a window, most likely first:

1. **The swarm never started, because the click on Launch did not reach the sheet** (a guess). It was a
   plain `click()` at a screen point, in the middle of the screen where another app's alert or update
   window opens, on a Mac where both have been seen over this app. The test did not check that the
   sheet had closed, so it could only report "no chips" 60 s later.
2. The app refused to open the tabs. The probe had no real terminals to open. The swarm would
   then be paused, with "3 launches in a row failed" in its header.
3. The chips are drawn but not exposed. Unlikely: the hand-off test finds `swarm-marker`, the next
   text in the same stack.

The test now refuses to click a covered Launch button, and fails at once if the sheet stays up. So the
next run tells 1 from 2 and 3, and the header in its recording tells 2 from 3.

**Also seen:** the stub's `read -t 0.5` is an error in macOS's bash 3.2. Each line of a prompt is then
taken as a prompt of its own. The first line names the task, so the tests still work.
