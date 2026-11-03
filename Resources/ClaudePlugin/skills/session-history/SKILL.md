---
name: session-history
description: Find what another agent session said, decided or did, with `flightdeck search`, `timeline` and `open`. Use when the user refers to earlier work ("what did the other session decide about X", "pick up where the API tab left off", "we fixed this last week", "find the conversation where…"), or when you need the reasons behind a change that the code and git log do not give.
---

# Finding past and parallel work

Flight Deck keeps a searchable index of every agent's transcripts on this Mac: Claude, Codex,
Gemini, Grok and OpenCode, open tabs and closed ones. Look there before you ask the user to repeat
something they already told another session.

If `flightdeck` is not on `PATH`, you are not inside Flight Deck. Ask the user.

## Search

`flightdeck search "<words>" [--limit N]` prints matches as JSON, best first. Each hit has:

- `conversationID` and `conversationName`: which conversation, and its title.
- `agent` and `projectPath`: which agent, in which project.
- `snippet`: the matched text (the match is marked with control characters).
- `transcriptPath` and `offset`: the transcript file and the byte offset of the match.
- `timestamp`: seconds since 2001-01-01 (Apple reference date).

Search with the words the other session would have used: a symbol, an error message, a file name.
Try two or three phrasings before you decide there is nothing.

## Read

- A tab that is open now: `flightdeck timeline <S> --limit 40` prints its latest page. Page back
  with `--before <start>`, where `<start>` is the value the previous page printed.
  `<S>` is a tab title, id or id prefix; `flightdeck ls . --json` lists the open tabs.
- A closed conversation: read its `transcriptPath` near `offset`. Read only the part you need; a
  transcript can be many megabytes. For example:
  `tail -c +<offset> <transcriptPath> | head -c 20000`
- To continue a past conversation as a tab, with its context: `flightdeck open <conversationID>
  --project <path>`. Do this only when the user wants that conversation resumed.

## Ask or read

- The other tab is open and idle, and you need a decision or an opinion: ask it with the
  peer-messaging skill.
- You need a fact it already wrote down, or the tab is busy or closed: read its transcript.
- Do not type into another tab (`flightdeck send`) only to get information. That starts a turn the
  user did not ask for.

## Report

Name the conversation (title and agent) when you use what it says, so the user can check it. A
transcript records what a session said, not proof that the work is correct; check the code.
