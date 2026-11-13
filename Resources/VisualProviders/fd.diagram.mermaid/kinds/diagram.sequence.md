# Sequence diagram

Show the order of messages between named participants: who calls whom, what comes back, and where it can fail.

Start with `sequenceDiagram`. Declare each participant once with an id and a label (`participant phone as Phone`). Use `->>` for a call, `-->>` for a reply, `alt`/`else` for a branch, `loop` for a retry, and `Note over a,b:` sparingly.

```mermaid
sequenceDiagram
  participant phone as Phone
  participant mac as Mac
  phone->>mac: pair(code)
  mac-->>phone: paired
```

## Rules for every Mermaid diagram

- Write only `diagram.mmd` (the source) and `visual.json` in the folder you are given.
- `visual.json` is `{"title": "<short title>", "caption": "<one line or null>", "states": []}`. A diagram has no states.
- Mermaid 12 syntax. No `%%{init}%%` directives, no `click` lines, no links, no HTML labels, no images: the diagram is drawn offline with `securityLevel: strict`, and anything that reaches outside the folder is refused.
- Give every node a short, stable id (`phone`, `hostd`, `queue`) and put the words in its label: people pin comments on node ids, so an id should still fit after the label is reworded.
- Keep it readable at about 760 points wide: at most a dozen or so nodes or participants. Split a bigger picture into two visuals rather than shrinking one.
- Name things the way the plan does.
