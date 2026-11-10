---
name: orchestrate
description: Open, drive, unblock and close other Flight Deck agent tabs with `flightdeck new`, `send --wait`, `prompt`, `answer` and `plan`. Use when work splits into independent streams that should run as visible tabs the user can watch and take over, when the user says "spin up a session", "have another agent do X", or "watch that tab", or when a tab you started is waiting on a dialog or a plan. Not for asking a tab a question or sending it a note, even one you opened (peer-messaging) or for running commands on another machine (delegate).
---

# Orchestrating Flight Deck tabs

A tab you open with `flightdeck new` is a full agent session in the sidebar. The user can read it,
type into it and take it over at any time. Prefer it to an in-process subagent when the work is
long, when the user wants to watch it, or when it should run on another agent or account.

If `flightdeck` is not on `PATH`, you are not inside Flight Deck. Do the work yourself.

## Names

- `self` is your own tab in every verb that takes a session.
- A session is also its exact title, its full id, or 4 or more leading characters of its id.
- A project is `.` (the project that holds this directory), its path, its name or an id prefix.
- Never guess agent or account names. `flightdeck options .` lists the ones `new` can open.

## Open

1. `flightdeck options .` shows each agent and account, with its index.
2. `flightdeck new . [--agent A [--account N]]` opens the tab and prints it as one line of JSON.
   Its `id` field is the name to use in every later command, so capture it:
   `id=$(flightdeck new . --agent codex | jq -r .id)`. Without `jq`, read `"id":"…"` from the line.
3. `flightdeck rename <id> "<short title>"` names it, so you and the user can tell the tabs apart.

Open only as many tabs as the work needs. Each tab uses its account's usage.

**Long jobs in a worktree.** For long implementation work, prefer `flightdeck new . --worktree NAME`
over a subagent with worktree isolation. It cuts a new branch NAME in a new git worktree and opens
the tab there; the JSON line has the tab's `id` and the worktree's path as `worktree`. Add
`--base REF` to start from something other than the current HEAD. Give it the task with
`send --wait`, and merge its branch when it is done. Unlike a subagent, the tab is visible and the
user can take it over.

## Give work

- `flightdeck send <S> --wait --timeout 1800 -- "<the whole task>"` types the task and blocks until
  that turn ends. A tab you just opened can answer `not_running` (exit 1) while its agent starts:
  run `flightdeck wait <S> --for idle --timeout 120`, then send again. Write the task so it stands alone: the new tab knows nothing of this conversation.
  Give it the goal, the files, what is done already, and where to write the result.
- Use `send --wait`. Do not use `send` and then `wait`: the tab is still idle when `send` returns, so
  `wait --for idle` returns at once.
- Without `--wait`, `send` returns after Flight Deck accepts the text. Use that to start several tabs
  at once, then wait on each one.
- For a long task, or one with quotes in it, write it to a file and pass `--file PATH` (or pipe
  it and pass `-` as the text) instead of quoting it inline.
- For a long result, ask the tab to write it to a file and tell you the path. Then read the file.
- `send` starts a turn in that tab, as if the user typed it. To ask a tab you opened a quick
  question, or to tell it something mid-task, use `flightdeck peer ask` / `peer send`
  (peer-messaging skill) instead.
- `--timeout` takes seconds or a duration: `1800`, `30m`, `1h`.

## Watch

- `flightdeck wait <S> --for idle|busy|waiting|gone [--timeout D]` blocks until the tab reaches that
  state. `waiting` means it asks something. Exit 1 with `timed_out` means the time ran out.
- `flightdeck ls . --json` shows each tab's `activity` (idle, busy, waiting) and any open prompt.
- `flightdeck timeline <S> --limit 20` prints the latest page of its transcript.
- `flightdeck tail --session <S>` streams its events as JSON lines.
- Never poll with `sleep`. Use `wait`.

## Unblock

When a tab is `waiting`:

1. `flightdeck prompt <S>` prints the dialog: its kind, call id, questions and numbered options.
2. Decide if you may answer it (see the next section). If not, tell the user what the tab asks.
3. `flightdeck answer <S> allow|deny --call <C>` answers a permission dialog.
   `flightdeck answer <S> '[[0]]' --call <C>` answers questions: one array of option numbers (from 0)
   for each question, in order. `--call` refuses the answer if a different dialog is open now.
4. For a plan waiting for review: `flightdeck plan approve <S> [--feedback F]`,
   `flightdeck plan reject <S> --feedback F`, or `flightdeck plan annotate <S> "<comment>"`.
5. `flightdeck abort <S>` presses Escape. Use it only when Flight Deck reports the tab as stuck on a
   dialog it cannot identify.

A sign-in dialog cannot be answered from the CLI. Tell the user.

## What you may approve

You act for the user, with no more authority than the user gave you.

- Answer a question or a permission dialog yourself only when the answer is inside the task the user
  asked for, and the action is one you would do yourself without asking.
- Never allow an action that deletes data, publishes, sends a message to a person, pushes, spends
  money or changes permission settings, unless the user asked for exactly that.
- Approve a plan only when the user told you to approve plans for this work. Otherwise read it, say
  what it does, and let the user decide. Rejecting with clear feedback is always permitted.
- When you are not sure, ask the user. A blocked tab costs less than a wrong approval.

## Finish

- Read each tab's result before you report it. Check the claim (run the test, read the diff); a tab
  that says "done" can be wrong.
- `flightdeck close <S>` closes a tab you opened when its work is finished and reported.
  Close only tabs you opened. `flightdeck closed` and `flightdeck reopen <id>` bring one back.
- If a tab must keep its context for later work, leave it open and say so.

## Exit codes

- 0: success.
- 1: `wait` or `send --wait` timed out (`timed_out`). The tab is still working; wait again.
- 2: a bad name or argument. The message lists the names that exist.
