---
name: bug-report
description: Open a draft bug report about Flight Deck itself with `flightdeck bug-report open`, for the user to read and send. Use when Flight Deck misbehaves (a `flightdeck` command fails in a way its help does not explain, a tab, status, intake, swarm, host or phone link contradicts what you can see, data is lost, it crashes), or when the user struggles with its planning or tasks (repeats a request about an intake, plan, review or task, undoes and retries, says they are confused or stuck, asks how to get out of a state). Not for bugs in the user's own project or in an agent CLI, or for a question that `--help` or the docs answer.
---

# Reporting a problem with Flight Deck

You open a draft. Flight Deck then asks the user whether to send it, and shows them every file that
would go. It always asks. You cannot send one, confirm one or press Send, and no verb does.

If `flightdeck` is not on `PATH`, you are not inside Flight Deck. Stop here.

## First, try to solve it

Help comes first, and the report goes beside it, never in its place. Look before you decide
that something is broken:

- An intake, plan or review: `flightdeck intake show <I>`.
- A task that does not run: `flightdeck swarm why <P> <TASK>`.
- A tab or its status: `flightdeck ls . --json`.
- A command: `flightdeck help <verb>`.

If that answers it, tell the user and stop: there is nothing to report. If you find a way out of the
state, give it first, and still open a draft when the state should not have been possible or was
hard to leave.

## When to open one

- `--kind bug`: Flight Deck did something wrong, and you can say what.
- `--kind struggle`: nothing may be broken, but the user fights the planning or task process. Two
  tries at the same thing is a sign; one question is not.

Do not open one for:

- a bug in the user's project, or a failing build or test there;
- a fault of the agent CLI itself (claude, codex, grok, gemini, opencode), its model or its usage limit;
- a refusal that says why, such as `out_of_scope`. That is a setting.

## At most once

- One draft per problem. While a draft waits, a second one about the same area is the same report.
- A refusal is a sentence that ends in its code, such as `(declined)`:
- `declined` means the user said no. Do not open another in this session, and do not bring it up.
- `already_reported` means a report about that area was sent today. Do not open another for it; a new
  fault there can wait until tomorrow.
- `too_many_waiting` means three drafts wait for the user already. Do not mention yours.
- `reports_off` means the user turned drafts off. Do not mention reports at all.

## Write the draft

Plain words, in this order, at most 5000 characters:

1. What the user was trying to do.
2. What happened. Quote the exact commands and the exact error text.
3. What was expected.
4. The ids of the tab and the intake, and the task if there is one.
5. What you already tried, and what each try showed.

Leave out code, secrets, and anything private: file contents, names of people, what the user's project
is about. Cut them out of error text too. Say only what you saw; mark a guess as a guess.

```
flightdeck bug-report open --kind bug --area tabs \
  --title "A closed tab came back after a relaunch" --description-file - <<'EOF'
The user closed the tab "api" and quit Flight Deck. After the relaunch the tab was open again.
Expected: it stays closed.
EOF
```

- `--area` is the part of Flight Deck: `planning` (intakes, rounds, plans, reviews), `tasks` (tasks
  and swarms), `tabs`, `phone`, `hosts` (other machines, cloud ones too), `guided`, or `other`.
- `--title` is one line, at most 200 characters, that names the fault and not the feature.
- `--intake <I>` names the intake. Give it when there is one.
- `--session <S>` names the tab it is about, when that is not yours.

It prints the draft's id, says on stderr that Flight Deck is asking, and returns at once. A quiet
notice appears in the sidebar, with your text and the name of your tab. A refusal prints its reason
and no id: then nothing waits for the user, and you say nothing about a report.

## Tell the user, in one statement

Only when `open` printed an id. Flight Deck asks the user itself, so you do not. Say once, as a fact,
beside your answer to what they asked, that it is asking:

> I drafted a report about this, and Flight Deck is asking in the sidebar whether to send it.

Do not ask "shall I send a report?", do not wait for an answer, and do not end your turn on it.
Carry on with the work.

Never say a report was sent, or will be. You know that only when `flightdeck bug-report status`
prints `sent`.

## Later

`flightdeck bug-report status <id>` prints `drafted` (not answered yet), `sent FD-K7M2XQ4R` or
`declined`. Run it when the user wants the reference, never in a loop. The answer does not come
to you by itself.
