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
#   build's CLI there. Anywhere else this exits at once, the payload unread. codex runs its hooks in
#   the shared app-server, whose environment is whichever tab started it, so its command names the
#   CLI (and the control socket) instead. It reports a hook that leaves its payload unread as a
#   failed one.
# - Only what is known to be a refusal gets out. From codex's CLI that is exit 2 and text that starts
#   as LockText.denied does: an older CLI, a usage error and a shell's syntax error exit 2 as well.
#   From the others' it is exit 0 and one line of JSON that starts with the refusal, exactly as
#   EditHook.deny writes it: agy reads `{}` as a refusal, and `allow` as an approval.
# - `-p` keeps a BASH_ENV file in the user's environment from printing into the answer.
agent="${1:-}"
case "$agent" in
  claude)
    [ -n "${AGENT_NAME:-}" ] || exit 0
    cli="${FLIGHTDECK_CLI:-}"
    refusal='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny",'
    ;;
  grok|gemini)
    [ -n "${AGENT_NAME:-}" ] || exit 0
    cli="${FLIGHTDECK_CLI:-}"
    refusal='{"decision":"deny",'
    ;;
  codex) cli="${2:-}" ;;
  *) exit 0 ;;
esac

# With stdin closed, the pipe of a $(…) below takes its number, and the CLI would wait on itself.
{ true 3<&0; } 2>/dev/null || exec </dev/null

said=""
status=0
if [ -f "$cli" ] && [ -x "$cli" ]; then
  if [ "$agent" = codex ]; then
    said="$("$cli" lock edit-hook --agent codex ${3:+--socket "$3"} 2>&1 >/dev/null)"
  else
    said="$("$cli" lock edit-hook --agent "$agent" 2>/dev/null)"
  fi
  status=$?
fi
/bin/cat >/dev/null 2>&1

if [ "$agent" = codex ]; then
  [ "$status" -eq 2 ] || exit 0
  case "$said" in
    "Flight Deck: "*) printf '%s\n' "$said" >&2; exit 2 ;;
  esac
elif [ "$status" -eq 0 ]; then
  case "$said" in
    *$'\n'*) ;;
    "$refusal"*"}") printf '%s\n' "$said" ;;
  esac
fi
exit 0
