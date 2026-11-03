#!/bin/sh
# Prints Flight Deck's session-start orientation for the agent. Every agent's startup hook (or its
# equivalent) runs this file or reads context/session-start.md directly, so there is one text.
# Whatever it prints becomes model context, so it prints nothing but that text, and it never fails:
# a missing file prints nothing and exits 0.
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 0
cat "$here/../context/session-start.md" 2>/dev/null
exit 0
