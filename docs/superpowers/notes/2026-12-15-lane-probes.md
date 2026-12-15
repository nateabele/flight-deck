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
| Does `br` find the main store without it? | Not always: see below (VERIFIED with `br` alone) | The same | The same |

**Corrected the same day, by Task 10:** `br` finds the main store by itself only where nothing nearer
wins. In a project that **ignores** `.beads`, a worktree has no `.beads`, and `br` then takes the first
`.beads` in a folder above the worktree, such as one in the user's home, before the main checkout's. The
first probes ran in `/private/tmp`, with no `.beads` above them. `BEADS_DB` stops it for Claude, Grok and
agy. Commands of Codex and OpenCode do not see that variable: see "The task store".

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

**Added by Task 10:** the reader knows both labels and reads the repository that a yes trusts. The carry
answers only for a lane's worktree whose repository is the tab's project.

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

**Added by Task 10:** agy has a reader too, so the tab says "waiting: folder trust". Flight Deck offers no
card and presses no key there. The 2 minutes are unchanged, so a person has that long to answer. The
screen's words are in agy 1.5.31's binary; the screen itself was last captured from 1.3.1.

## The task store

**`br where` in a worktree** names the main checkout's `.beads` (VERIFIED, br 0.6.0), with nothing
set. It does so:

- where `.beads` is tracked, so the worktree has its own `issues.jsonl` and `config.yaml`, and where
  it is ignored, so the worktree has no `.beads` at all;
- from a subfolder, and from a detached worktree;
- where the main checkout has no `beads.db` yet: it is made there, not in the worktree.

**It does not where a folder above has a `.beads`** (VERIFIED, br 0.6.0, in a worktree under a home that
has one), unless the worktree has a `.beads` of its own:

| In the worktree | `br where` names |
|---|---|
| No `.beads` (the project ignores it) | **The home's `.beads`** |
| No `.beads`, with `BEADS_DB` set | The main checkout's |
| A tracked `.beads`, without a `beads.db` | The main checkout's |
| An **empty** `.beads` folder | The main checkout's, and git shows nothing new |

So an empty `.beads` folder, made with the worktree, would be right for every agent.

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
the main `.beads` can go there. `git commit` fails in both places, as it does today. A Codex set to full
access has neither limit. `BEADS_DB` changes nothing here.

**What a commit in a worktree needs** (VERIFIED by Task 10 with `codex sandbox`, 0.177.4, no model turn).
The whole git folder in `writable_roots` is not enough: Codex follows the worktree's `.git` file and keeps
that part read-only, unless that part is named itself. With these four a commit works, also on a packed
branch, and without any one of them it fails:

- `<repo>/.git/worktrees/<name>`
- `<repo>/.git/objects`
- `<repo>/.git/refs/heads/fc`
- `<repo>/.git/logs/refs/heads/fc`

Main's branch, the git config, the hooks, the main checkout's files and the worktree's own `.git` file
stay read-only. Git may print `Unable to create '…/packed-refs.lock'` after a commit that worked. That
is its housekeeping.

**Decided: Flight Deck adds none of these four**, only the main `.beads`. Codex protects the first one on
purpose: an agent that can write it can point the worktree at a git config of its own, and git run there
outside the sandbox would obey it (reasoned, not tried). So a Codex agent in that sandbox asks before it
commits, on a branch as on main. The main `.beads` is added only where it is a real folder of the main
checkout: an agent there could make it a link, and any folder would become writable.

**`writable_roots` is ignored once a permission profile is set** (VERIFIED with `codex sandbox`, and in
what `thread/start` answers). Flight Deck sets one, `CodexControlAccess`, for each tab whose sandbox is not
chosen in Preferences. The folders must then be in `permissions.<profile>.filesystem`.

**A writable folder with a link in its path stops every command** (VERIFIED): "symlinked writable roots are
not supported". Real paths only.

**That same profile replaces the account's own `sandbox_mode`** (VERIFIED in what `thread/start` answers):
with `sandbox_mode = "read-only"` in `config.toml`, the thread is workspace-write. This is not new and not
about branches.

(The probe repositories were in a temporary folder, which that sandbox lets Codex write by default. The
runs above excluded it, `excludeSlashTmp` and `excludeTmpdirEnvVar`.)

## Where claude keeps a conversation

Probed by Task 10 (VERIFIED, claude 2.1.347, `claude -p` against a scripted server on this Mac, no login and
no real model turn).

| What was done | Result |
|---|---|
| An agent in a worktree ran `cd <main checkout>` | Its records say the new folder, and the **file stays** under the worktree's folder in `projects/` |
| `claude --resume <id>` in the worktree, after that | The whole conversation, in the same file |
| The same, with the file filed only under the main checkout, or only under an unrelated folder | Resumed too, and the file stays where it is |

So this claude finds a conversation wherever it is filed. Flight Deck's own watcher looks only under the
tab's folder, and older claudes did too (READ, from Flight Deck's code). When a branch's tab starts again,
its transcript therefore goes to the folder the tab starts in, if none is there yet.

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
