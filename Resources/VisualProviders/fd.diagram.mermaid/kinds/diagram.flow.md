# Flow diagram

Show steps and decisions in order: a process, a request's path, or how data moves.

Start with `flowchart TD`. Use `{question?}` for a decision with labelled edges (`-- yes -->`), `([start])` and `([end])` for the ends, and keep one main path from top to bottom.

```mermaid
flowchart TD
  start([Agent writes draft]) --> check{Valid?}
  check -- yes --> final[r1 is final]
  check -- no --> retry[Retry with reasons]
```

## Rules for every Mermaid diagram

- Write only `diagram.mmd` (the source) and `visual.json` in the folder you are given.
- `visual.json` is `{"title": "<short title>", "caption": "<one line or null>", "states": []}`. A diagram has no states.
- Mermaid 12 syntax. No `%%{init}%%` directives, no `click` lines, no links, no HTML labels, no images: the diagram is drawn offline with `securityLevel: strict`, and anything that reaches outside the folder is refused.
- Give every node a short, stable id (`phone`, `hostd`, `queue`) and put the words in its label: people pin comments on node ids, so an id should still fit after the label is reworded.
- Keep it readable at about 760 points wide: at most a dozen or so nodes or participants. Split a bigger picture into two visuals rather than shrinking one.
- Name things the way the plan does.
