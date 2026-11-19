---
name: switch-account
description: Move this conversation to another account or account pool in Flight Deck, with `flightdeck account pick` or `flightdeck account switch`. Use when the user asks to switch, change or move accounts ("switch to my work account", "this account hit its limit", `$switch-account`, `/switch-account`).
---

# Switching this conversation to another account

Flight Deck normally answers `/switch-account` (grok) and `$switch-account` (codex)
itself, before you see the message: it blocks the prompt and opens its own account picker. You are
reading this because that did not happen, or because the user asked in words. Do the following and
nothing else.

If `flightdeck` is not on `PATH`, you are not inside Flight Deck. Say so.

- **No account named:** run `flightdeck account pick`. It opens Flight Deck's account picker over
  this tab. Tell the user to choose there.
- **An account named** (an email, an account name or a pool name): run
  `flightdeck account switch -- <what they named>`. Every word after `--` is the target, so a name
  with spaces needs no quotes. `flightdeck account list` shows what is available.

Then report the one line it printed, and stop. Do not carry on with the previous task: moving the
conversation ends this turn, and Flight Deck resumes the same conversation on the other account.

If the command refuses (a swarm agent, a sleeping tab, an agent that cannot be moved), relay the
reason as printed.
