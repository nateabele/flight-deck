#!/bin/bash
# Turns a one-shot voice marker into "you are on a voice call" context for exactly one turn.
#
# The Mac writes a marker (see Sources/FleetKit/VoiceTurnMarker.swift) just before it types a
# voice prompt or answer from the phone. `flightdeck voice-turn` consumes it and prints
# context/voice-turn.md: as plain stdout on UserPromptSubmit, which claude injects as context,
# or as additionalContext JSON on PostToolUse. It prints nothing when no marker matches.
#
# Same contract as record.sh: no FLIGHT_DECK_EVENT_DIR means no Flight Deck, exit 0 on every
# path, never `exec` the CLI, and hooks.json invokes this path QUOTED (see record.sh for why).
# Unlike record.sh, stdout is NOT redirected: it is the context. Stderr is, and an older CLI
# without `voice-turn` prints nothing here, whatever it exits with.
[ -n "${FLIGHT_DECK_EVENT_DIR:-}" ] || exit 0
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 0
if [ -x "${FLIGHTDECK_CLI:-}" ]; then
  "$FLIGHTDECK_CLI" voice-turn --text-file "$here/../context/voice-turn.md" 2>/dev/null
else
  cat >/dev/null
fi
exit 0
