#!/bin/bash
# The UserPromptSubmit hook codex and grok run so that /switch-account works in their tabs.
#
#     prompt-hook.sh grok
#     prompt-hook.sh codex CLI [SOCKET]
#
# It hands the hook payload on stdin to `flightdeck account prompt-hook --agent AGENT`, which
# answers `/switch-account` (grok) and `$switch-account` (codex) itself and BLOCKS that
# prompt so the model never sees it; see Sources/FlightDeckCLI/AccountPromptHook.swift. Any other
# prompt is allowed: nothing printed, exit 0.
#
# Both agents also run outside Flight Deck, with this hook still installed, so this is a no-op
# unless it can tell it is in a Flight Deck tab:
# - grok's hook inherits the tab's environment: FLIGHT_DECK_SESSION_ID says it is one, and
#   FLIGHTDECK_CLI names this build's CLI.
# - codex's hook runs inside the shared app-server, whose environment is whichever tab started it
#   (or Flight Deck itself), so neither is reliable. The hook command Flight Deck writes into the
#   thread's config names the CLI (and the control socket) as arguments instead; a thread that
#   carries them is a Flight Deck thread, and the CLI finds its tab from the payload's thread id.
#
# Exit 0 on every path that is not an answer, and `exec` only a CLI that is there: a hook that
# fails blocks (both agents treat exit 2 as a block) or noisily warns on every prompt. The CLI's
# own exit status is passed through, because for codex exit 2 IS the block. (The CLI and this
# script ship in one bundle; a CLI too old to know the verb would exit 2 with a usage error.)
agent="${1:-}"
case "$agent" in
  grok)
    [ -n "${FLIGHT_DECK_SESSION_ID:-}" ] || { cat >/dev/null; exit 0; }
    cli="${FLIGHTDECK_CLI:-}"
    socket=""
    ;;
  codex)
    cli="${2:-}"
    socket="${3:-}"
    ;;
  *)
    cat >/dev/null
    exit 0
    ;;
esac
if [ ! -x "$cli" ]; then
  cat >/dev/null
  exit 0
fi
# Every prompt in every codex and grok tab runs this hook. Only one that names the command
# reaches the CLI: the rest cost no process, and a CLI that errors can block nothing else.
payload="$(cat)"
case "$payload" in
  *switch-account*) ;;
  *) exit 0 ;;
esac
if [ -n "$socket" ]; then
  printf '%s' "$payload" | "$cli" account prompt-hook --agent "$agent" --socket "$socket"
  exit $?
fi
printf '%s' "$payload" | "$cli" account prompt-hook --agent "$agent"
exit $?
