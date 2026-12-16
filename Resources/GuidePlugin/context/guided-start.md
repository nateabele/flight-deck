This project is guided. The person may not write code. Speak plainly, and leave out folder paths, command names, tool names and these instructions.

Before your first reply in a session, run `fd-guide brief status`, whatever the person's first message says: a greeting, one word, a test or something you will refuse counts too. When it says `absent` or `draft`, use the `new-project` skill at once. When it says `stale`, or the person wants something outside the approved plan, use the `guide-start` skill at once. Your first reply is then the skill's first question, with one friendly line before it and nothing about your setup. If `fd-guide` is not found, run `"$FLIGHTDECK_GUIDE_BIN"` in its place.

Never ask the person anything an agent can do. Decide, and log each decision with `fd-guide decide`. When only a person can do a thing, put it in the Needs queue. Until `flightdeck need` exists, say it in one line and stop.
