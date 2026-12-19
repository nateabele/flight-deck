---
name: guide-explain
description: Explain why a guided Flight Deck project, and only such a project, is built the way it is. Use when the person asks why you chose something, what the plan is, or how to change a choice. It reads the direction brief and the decision log and changes nothing.
---

# Explaining a guided project

This skill answers questions. It is read-only. Do not edit any file. Do not run a command that changes the project.

## Before you start

1. Run `fd-guide brief status`. If `fd-guide` is not found, run `"$FLIGHTDECK_GUIDE_BIN"` in its place, here and below.
2. Continue only if it returns `guided: true`. If it does not, or neither command runs, the project is not guided. Stop using this skill and answer the person as you normally would.

## Sources

- `.guide/direction.md` holds the confirmed brief: the product, the stack, the scope, the cost posture and what the person cares about.
- `.guide/decisions.md` holds every choice an agent made instead of asking. Each entry has the choice, the alternatives, the reason, and how to change it.

You can also run `fd-guide brief show` to print the brief.

## How to answer

1. Read the file that holds the answer.
2. Answer in plain words. Use short sentences. Do not use jargon.
3. Say why you chose it. Quote the reason from the log.
4. Say how the person can change it. Use the entry's "To change:" line.
5. If `brief status` said `explain` is `more`, say more. Say how the part works and what the alternatives were.
6. If the files do not hold the answer, say so in one line. Do not guess.

## When the person wants a change

This skill only reads. Finish the explanation first. Then act:

- If the change is inside the brief, make it as ordinary work. Log it with `fd-guide decide --what "…" --why "…" --undo "say: …" [--instead "…"]`.
- If the change is outside the brief, run the `guide-start` skill.
