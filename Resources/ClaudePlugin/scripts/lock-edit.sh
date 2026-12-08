#!/bin/bash -p
# The hook claude, codex, grok and agy run before they edit a file, so that two agents on one
# Flight Control project do not edit the same file at once.
#
#     lock-edit.sh claude | grok | gemini
#     lock-edit.sh codex CLI [SOCKET]
#
# It hands the payload on stdin to `flightdeck lock edit-hook --agent AGENT`, which asks Flight Deck
# and answers a held file with that agent's own refusal.
#
# It runs in the user's own tabs too, and in agents started outside Flight Deck, so everything but
# a refusal is silence and exit 0:
# - AGENT_NAME is set only in a Flight Control project's tabs, and FLIGHTDECK_CLI names this
#   build's CLI there. codex runs its hooks in the shared app-server, whose environment is whichever
#   tab started it, so its command names the CLI (and the control socket) instead.
# - Only a refusal is printed. agy reads `{}` as one and `allow` as an approval, so whatever else a
#   CLI prints is dropped.
# - Only codex refuses by exit status, and an older CLI exits 2 on a verb it does not know. Its
#   usage errors start with "flightdeck: ", which a refusal never does.
# - The payload is read to its end: codex reports a hook that closes its stdin as a failed one.
# - `-p` keeps a BASH_ENV file in the user's environment from printing into the answer.
agent="${1:-}"
cli=""
case "$agent" in
  claude|grok|gemini) [ -z "${AGENT_NAME:-}" ] || cli="${FLIGHTDECK_CLI:-}" ;;
  codex) cli="${2:-}" ;;
esac
if [ ! -f "$cli" ] || [ ! -x "$cli" ]; then
  /bin/cat >/dev/null 2>&1
  exit 0
fi

if [ "$agent" = codex ]; then
  said="$("$cli" lock edit-hook --agent codex ${3:+--socket "$3"} 2>&1 >/dev/null)"
  status=$?
  if [ "$status" -eq 2 ] && [ -n "$said" ]; then
    case "$said" in
      "flightdeck: "*) ;;
      *) printf '%s\n' "$said" >&2; exit 2 ;;
    esac
  fi
else
  said="$("$cli" lock edit-hook --agent "$agent" 2>/dev/null)"
  status=$?
  if [ "$status" -eq 0 ]; then
    case "$said" in
      "{"*'"deny"'*) printf '%s\n' "$said" ;;
    esac
  fi
fi
# A CLI that failed may have left the payload unread.
[ "$status" -eq 0 ] || /bin/cat >/dev/null 2>&1
exit 0
