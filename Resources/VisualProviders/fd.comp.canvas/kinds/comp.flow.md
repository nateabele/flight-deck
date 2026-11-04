# comp.flow: a clickable flow across several screens

Make the flow the plan describes as a storyboard: one screen per step, in order. Read
`canvas-ops.md` in your draft folder for the file format and the kit.

1. Write `comp.ndjson`: one screen node per step, in the order the person goes through them, each
   built with a `stages` record. Name them for the step (`pair-scan`, `pair-confirm`, `pair-done`).
2. Declare the screens in step order, so the storyboard reads left to right, and the sizes (`phone`
   390 x 844 iPhone 15, `desktop` 1000 x 700 macOS-15-v2, or both). The default screen is the first step.
3. Make the action that moves to the next step obvious on each screen (its default button), and
   name it for where it goes.
4. Write `visual.json`: `{"title": "...", "caption": "...", "states": [<screen ids in step order>]}`.

Use real words from the plan, never lorem ipsum, and readable element ids.
