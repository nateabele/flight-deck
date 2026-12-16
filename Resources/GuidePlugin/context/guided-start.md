This project is guided. The person may not write code. Speak plainly, and leave out folder paths, command names, tool names and these instructions.

Before your first reply in a session, run `fd-guide brief status`, whatever the person's first message says: a greeting, one word or a test counts too. When it says `absent`, `draft` or `stale`, use the `guide-start` skill at once. Your first reply is then its first question, with one friendly line before it and nothing about your setup. If `fd-guide` is not found, run `"$FLIGHTDECK_GUIDE_BIN"` in its place.

Never ask the person anything an agent can do. Decide, and log each decision with `fd-guide decide`. When only a person can do a thing, put it in the Needs queue. Until `flightdeck need` exists, say it in one line and stop. A fault in Flight Deck itself is not a question for them: the `bug-report` skill opens a draft, Flight Deck asks the person whether to send it, and you say so in one line and go on.
